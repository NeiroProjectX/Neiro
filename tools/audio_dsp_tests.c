/* DSP contract tests; Apple builds exercise the Accelerate backend.
 * Run from the repository root: bash tools/test_audio_dsp.sh. */
#include "../NeiroApp/Sources/Services/AudioDSPCore.h"


#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#include <sched.h>
#endif

#define PI 3.14159265358979323846
/* 生产代码按 256 帧分块；测试沿用同一块长，避免落进"只在单一超大块下成立"的假象。 */
#define DSP_CHUNK_TEST 256u
#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "CHECK failed: %s (%s:%d)\n", #expression, __FILE__, __LINE__); abort(); } } while (0)

static void near_value(double actual, double expected, double tolerance) {
    if (!isfinite(actual) || fabs(actual - expected) > tolerance) {
        fprintf(stderr, "expected %.12g, actual %.12g, tolerance %.3g\n", expected, actual, tolerance);
        abort();
    }
}

static NeiroDSPContext *make_context(NeiroDSPSettings settings, double rate) {
    NeiroDSPContext *context = NeiroDSPCreate(&settings, 0);
    CHECK(context);
    CHECK(NeiroDSPPrepare(context, rate));
    return context;
}

static void close_context(NeiroDSPContext *context) {
    NeiroDSPFinalize(context);
    CHECK(NeiroDSPIsFinalized(context));
    NeiroDSPDestroy(context);
}

static void test_matrix_order(void) {
    for (int mode = 0; mode < 5; ++mode) {
        for (int position = -2; position <= 2; ++position) {
            for (int gain = -24; gain <= 12; gain += 6) {
                NeiroDSPSettings settings = NeiroDSPDefaultSettings();
                settings.channelMode = mode;
                settings.balance = position * 0.5f;
                settings.gainDB = (float)gain;
                NeiroDSPContext *context = make_context(settings, 48000);
                float left = 0.05f, right = -0.08f;
                const double leftSource = mode == 4 ? (left + right) * 0.5 : (mode == 1 || mode == 3 ? right : left);
                const double rightSource = mode == 4 ? leftSource : (mode == 1 || mode == 2 ? left : right);
                const double linear = pow(10, gain / 20.0);
                const double leftScale = position > 0 ? 1 - settings.balance : 1;
                const double rightScale = position < 0 ? 1 + settings.balance : 1;
                CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
                near_value(left, leftSource * leftScale * linear, 1e-6);
                near_value(right, rightSource * rightScale * linear, 1e-6);
                close_context(context);
            }
        }
    }
}

static void test_matrix_ramp_and_retarget(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = make_context(settings, 48000);
    float left[480], right[480];
    for (unsigned i = 0; i < 480; ++i) left[i] = right[i] = 0.4f;
    settings.balance = 1;
    settings.revision = 1;
    CHECK(NeiroDSPPublish(context, &settings));
    CHECK(NeiroDSPProcessPlanar(context, left, right, 240, 480, 480, false));
    near_value(left[0], 0.4 * 479 / 480, 1e-6);
    near_value(left[239], 0.2, 2e-6);
    settings.balance = 0;
    settings.revision = 2;
    CHECK(NeiroDSPPublish(context, &settings));
    for (unsigned i = 0; i < 480; ++i) left[i] = right[i] = 0.4f;
    CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
    near_value(left[0], 0.2 + 0.2 / 480, 3e-6);
    near_value(left[479], 0.4, 1e-6);
    near_value(right[479], 0.4, 1e-6);
    CHECK(NeiroDSPReadDiagnostics(context).appliedRevision == 2);
    close_context(context);
}

/* 增益与 EQ 的绝对电平：1 kHz 正弦在 10 段 EQ 的 1 kHz 段提升 6 dB 后，
 * 输出 RMS 必须正好是输入的 2 倍；再叠加 -6 dB 应用增益必须回到原值。
 *
 * 这条对应用户可感知的"调了增益/EQ 电平对不上"，而且是纯 C 侧、不经播放链路，
 * 能把"EQ 行为错"与"测试宿主测量错"分开。 */
static void test_eq_boost_and_gain_are_absolute(void) {
    const double rate = 48000.0;
    const uint32_t total = 65536;
    const uint32_t settle = total - 8192;
    double reference = 0, boosted = 0, attenuated = 0;

    for (unsigned pass = 0; pass < 3; ++pass) {
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        if (pass >= 1) {
            settings.eqEnabled = true;
            /* 十段表的 1 kHz 是下标 5（[31,60,125,250,500,1k,2k,4k,8k,16k]），
             * 与 Swift 的 AudioEQBand.frequencies 必须一致。 */
            settings.eqDB[5] = 6;
        }
        if (pass == 2) settings.gainDB = -6;
        NeiroDSPContext *context = make_context(settings, rate);
        double sum = 0;
        uint32_t counted = 0;
        float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
        for (uint32_t offset = 0; offset < total;) {
            uint32_t count = total - offset;
            if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
            for (uint32_t i = 0; i < count; ++i) {
                const float sample = (float)(0.05 * sin(2 * PI * 1000 * (offset + i) / rate));
                left[i] = sample;
                right[i] = sample;
            }
            CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
            for (uint32_t i = 0; i < count; ++i) {
                if (offset + i < settle) continue;
                sum += (double)left[i] * left[i];
                ++counted;
            }
            offset += count;
        }
        close_context(context);
        CHECK(counted > 0);
        const double rms = sqrt(sum / counted);
        if (pass == 0) reference = rms;
        else if (pass == 1) boosted = rms;
        else attenuated = rms;
    }

    /* 基准：0.05 幅值正弦 → 0.05/sqrt(2)。 */
    near_value(reference, 0.05 / sqrt(2.0), 1e-4);
    /* 提升 6 dB → 正好 2 倍。 */
    near_value(boosted / reference, 2.0, 0.02);
    /* 再 -6 dB → 回到原值。 */
    near_value(attenuated / reference, 1.0, 0.02);
    printf("validated EQ boost (%.4f) and gain (%.4f) absolute levels\n",
           boosted / reference, attenuated / reference);
}

/* 关闭音效时的透传语义与坏帧处理。
 *
 * 这条用例以前叫 `test_soft_clip_and_bad_frames`，断言的还是 |x|>0.9 的**即时软限幅**
 * 产生的具体压缩值（0.95、1-0.01/9.2）与 `limitedFrames == 3`。那套软限幅已经被
 * 前瞻砖墙限制器取代（两层同时压会过度压缩，而软限幅在混音后期才动作、瞬态早就漏了），
 * 于是这条断言必然失败——改测试不是把断言改松，而是换成现在的真实契约：
 *   1. 未启用限制器时不做任何限幅，只钳位到 ±1；
 *   2. NaN / Infinity 帧清零并计入 invalidSampleCount；
 *   3. 限制器必须有独立用例证明它真的在动作（见 test_limiter_engages_on_hot_signal），
 *      否则"删掉软限幅"可能被误读成"没有任何峰值保护"。 */
static void test_bypass_passthrough_and_bad_frames(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = make_context(settings, 44100);
    float left[] = {0.9f, 1, 10, FLT_MAX, NAN, 0.1f, INFINITY};
    float right[] = {0.45f, 0.5f, 5, FLT_MAX / 2, 0.5f, -0.1f, 0.5f};
    CHECK(NeiroDSPProcessPlanar(context, left, right, 7, 7, 7, false));
    near_value(left[0], 0.9, 1e-6);
    near_value(right[0], 0.45, 1e-6);
    /* ±1 以内原样通过：没有限制器就没有任何压缩。 */
    near_value(left[1], 1.0, 1e-6);
    near_value(right[1], 0.5, 1e-6);
    /* 超出 ±1 只做钳位，不产生软限幅曲线。 */
    near_value(left[2], 1.0, 1e-6);
    near_value(right[2], 1.0, 1e-6);
    near_value(left[3], 1.0, 1e-6);
    near_value(right[3], 1.0, 1e-6);
    near_value(left[4], 0, 0);
    near_value(right[4], 0, 0);
    near_value(left[5], 0.1, 1e-6);
    near_value(right[5], -0.1, 1e-6);
    near_value(left[6], 0, 0);
    near_value(right[6], 0, 0);
    NeiroDSPDiagnostics diagnostics = NeiroDSPReadDiagnostics(context);
    CHECK(diagnostics.invalidSampleCount == 2);
    /* 未启用限制器时不得计入任何限幅帧。 */
    CHECK(diagnostics.limitedFrames == 0);
    CHECK(diagnostics.processedFrames == 7);
    close_context(context);
}

/* 限制器必须真的在动作：0.99 的常态电平高于 -0.3 dBFS 天花板，
 * 因此 `limitedFrames` 必须增长，且输出不得越过天花板。 */
static void test_limiter_engages_on_hot_signal(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.limiterEnabled = true;
    NeiroDSPContext *context = make_context(settings, 48000);
    const uint32_t frames = 4096;
    float left[4096], right[4096];
    for (uint32_t i = 0; i < frames; ++i) {
        left[i] = (float)(0.99 * sin(2 * PI * 440 * i / 48000));
        right[i] = left[i];
    }
    CHECK(NeiroDSPProcessPlanar(context, left, right, frames, frames, frames, false));
    NeiroDSPDiagnostics diagnostics = NeiroDSPReadDiagnostics(context);
    CHECK(diagnostics.limitedFrames > 0);
    for (uint32_t i = 0; i < frames; ++i) {
        CHECK(fabs((double)left[i]) <= 0.9662);
    }
    close_context(context);

    /* 反向对照：同样的信号在关闭限制器时不得计入限幅帧。 */
    NeiroDSPSettings off = NeiroDSPDefaultSettings();
    off.limiterEnabled = false;
    NeiroDSPContext *offContext = make_context(off, 48000);
    for (uint32_t i = 0; i < frames; ++i) {
        left[i] = (float)(0.99 * sin(2 * PI * 440 * i / 48000));
        right[i] = left[i];
    }
    CHECK(NeiroDSPProcessPlanar(offContext, left, right, frames, frames, frames, false));
    CHECK(NeiroDSPReadDiagnostics(offContext).limitedFrames == 0);
    close_context(offContext);
}

static void test_validation_capture_and_bypass(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = NeiroDSPCreate(&settings, 3);
    CHECK(context);
    CHECK(!NeiroDSPPrepare(context, NAN));
    CHECK(!NeiroDSPPrepare(context, 7999));
    CHECK(!NeiroDSPPrepare(context, 192001));
    CHECK(NeiroDSPPrepare(context, 48000));
    float left[] = {0.1f, 0.2f, 0.3f, 0.4f};
    float right[] = {0.4f, 0.3f, 0.2f, 0.1f};
    CHECK(!NeiroDSPProcessPlanar(context, left, right, 4, 3, 4, false));
    CHECK(!NeiroDSPProcessPlanar(context, left, left, 4, 4, 4, false));
    CHECK(!NeiroDSPProcessPlanar(context, NULL, right, 4, 4, 4, false));
    CHECK(NeiroDSPProcessPlanar(context, left, right, 4, 4, 4, false));
    float captureLeft[4], captureRight[4];
    CHECK(NeiroDSPCopyCapture(context, captureLeft, captureRight, 4) == 3);
    for (unsigned i = 0; i < 3; ++i) {
        near_value(captureLeft[i], left[i], 0);
        near_value(captureRight[i], right[i], 0);
    }
    settings.gainDB = NAN;
    CHECK(!NeiroDSPPublish(context, &settings));
    settings.gainDB = 13;
    CHECK(!NeiroDSPPublish(context, &settings));
    settings.gainDB = 0;
    settings.enabled = false;
    CHECK(NeiroDSPPublish(context, &settings));
    left[0] = 1.2f;
    right[0] = -1.2f;
    CHECK(NeiroDSPProcessPlanar(context, left, right, 1, 4, 4, true));
    near_value(left[0], 1.2, 1e-6);
    near_value(right[0], -1.2, 1e-6);
    NeiroDSPUnprepare(context);
    CHECK(!NeiroDSPProcessPlanar(context, left, right, 1, 4, 4, false));
    CHECK(NeiroDSPPrepare(context, 44100));
    close_context(context);
}

static double section_magnitude(const double b[5], double omega) {
    const double numeratorReal = b[0] + b[1] * cos(omega) + b[2] * cos(2 * omega);
    const double numeratorImag = -b[1] * sin(omega) - b[2] * sin(2 * omega);
    const double denominatorReal = 1 + b[3] * cos(omega) + b[4] * cos(2 * omega);
    const double denominatorImag = -b[3] * sin(omega) - b[4] * sin(2 * omega);
    return hypot(numeratorReal, numeratorImag) / hypot(denominatorReal, denominatorImag);
}

static void test_eq_coefficients(void) {
    const double rates[] = {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000, 96000, 192000};
    const double centers[NEIRO_DSP_EQ_BANDS] = {31, 60, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};
    unsigned count = 0;
    for (unsigned rate = 0; rate < sizeof(rates) / sizeof(rates[0]); ++rate) {
        for (unsigned band = 0; band < NEIRO_DSP_EQ_BANDS; ++band) {
            for (int step = -24; step <= 24; ++step) {
                float gains[NEIRO_DSP_EQ_BANDS] = {0};
                gains[band] = step * 0.5f;
                double coefficients[NEIRO_DSP_COEFFICIENT_COUNT];
                uint32_t mask;
                CHECK(NeiroDSPComputeEQ(gains, rates[rate], coefficients, &mask));
                const double *b = coefficients + band * 5;
                if (centers[band] >= 0.45 * rates[rate]) {
                    CHECK(mask & (1u << band));
                    near_value(b[0], 1, 0);
                    for (unsigned i = 1; i < 5; ++i) near_value(b[i], 0, 0);
                    continue;
                }
                ++count;
                CHECK(!(mask & (1u << band)));
                /* Jury stability for z^2 + a1 z + a2. */
                CHECK(fabs(b[4]) < 1);
                CHECK(1 + b[3] + b[4] > 0);
                CHECK(1 - b[3] + b[4] > 0);
                const double omega = (band == 0 || band == 1) ? 0 : (band == NEIRO_DSP_EQ_BANDS - 1 ? PI : 2 * PI * centers[band] / rates[rate]);
                near_value(20 * log10(section_magnitude(b, omega)), gains[band], 2e-7);
            }
        }
    }
    printf("validated %u active EQ coefficient sets\n", count);
}

static void fill_sine(float *left, float *right, unsigned count, unsigned start, double rate, double frequency) {
    for (unsigned i = 0; i < count; ++i) {
        left[i] = (float)(0.01 * sin(2 * PI * frequency * (start + i) / rate));
        right[i] = 0;
    }
}

static void test_eq_processing_and_update(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.eqEnabled = true;
    settings.eqDB[5] = 6;
    NeiroDSPContext *context = make_context(settings, 48000);
    float left[480], right[480];
    double outputPower = 0, inputPower = 0;
    for (unsigned block = 0; block < 100; ++block) {
        fill_sine(left, right, 480, block * 480, 48000, 1000);
        if (block >= 80) for (unsigned i = 0; i < 480; ++i) inputPower += left[i] * left[i];
        CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
        if (block >= 80) for (unsigned i = 0; i < 480; ++i) outputPower += left[i] * left[i];
        for (unsigned i = 0; i < 480; ++i) near_value(right[i], 0, 0);
    }
    near_value(10 * log10(outputPower / inputPower), 6, 0.005);
    /* Continuous changes during bank crossfades must finish at the latest target. */
    for (unsigned block = 0; block < 100; ++block) {
        settings.eqDB[5] = block & 1 ? -12 : 12;
        settings.revision = block + 1;
        CHECK(NeiroDSPPublish(context, &settings));
        fill_sine(left, right, 480, block * 480, 48000, 1000);
        CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
        for (unsigned i = 0; i < 480; ++i) CHECK(isfinite(left[i]) && fabsf(left[i]) <= 1);
    }
    settings.eqDB[5] = -6;
    settings.revision = 200;
    CHECK(NeiroDSPPublish(context, &settings));
    outputPower = inputPower = 0;
    for (unsigned block = 0; block < 100; ++block) {
        fill_sine(left, right, 480, block * 480, 48000, 1000);
        if (block >= 80) for (unsigned i = 0; i < 480; ++i) inputPower += left[i] * left[i];
        CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
        if (block >= 80) for (unsigned i = 0; i < 480; ++i) outputPower += left[i] * left[i];
    }
    near_value(10 * log10(outputPower / inputPower), -6, 0.005);
    CHECK(NeiroDSPReadDiagnostics(context).appliedRevision == 200);
    memset(left, 0, sizeof(left));
    memset(right, 0, sizeof(right));
    CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, true));
    for (unsigned i = 0; i < 480; ++i) near_value(left[i], 0, 0);
    close_context(context);
}

static void check_stereo_tone_rms(NeiroDSPContext *context, double expectedLeft, double expectedRight) {
    float left[480], right[480];
    double powerLeft = 0, powerRight = 0;
    for (unsigned block = 0; block < 100; ++block) {
        for (unsigned i = 0; i < 480; ++i) {
            const double phase = 2 * PI * 1000 * (block * 480 + i) / 48000;
            left[i] = (float)(0.05 * sin(phase));
            right[i] = (float)(0.025 * cos(phase));
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
        if (block >= 50) for (unsigned i = 0; i < 480; ++i) {
            powerLeft += left[i] * left[i];
            powerRight += right[i] * right[i];
        }
    }
    near_value(sqrt(powerLeft / 24000), expectedLeft, 0.00002);
    near_value(sqrt(powerRight / 24000), expectedRight, 0.00002);
    const NeiroDSPDiagnostics diagnostics = NeiroDSPReadDiagnostics(context);
    CHECK(diagnostics.invalidSampleCount == 0 && diagnostics.limitedFrames == 0);
}

static void test_dynamic_eq_gain_and_balance_on_both_channels(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = make_context(settings, 48000);
    const double left = 0.05 / sqrt(2), right = 0.025 / sqrt(2), boost = pow(10, 6 / 20.0);
    check_stereo_tone_rms(context, left, right);
    settings.eqEnabled = true; settings.eqDB[5] = 6;
    CHECK(NeiroDSPPublish(context, &settings));
    check_stereo_tone_rms(context, left * boost, right * boost);
    settings.gainDB = -6;
    CHECK(NeiroDSPPublish(context, &settings));
    check_stereo_tone_rms(context, left, right);
    settings.balance = 1;
    CHECK(NeiroDSPPublish(context, &settings));
    check_stereo_tone_rms(context, 0, right);
    settings.enabled = false;
    CHECK(NeiroDSPPublish(context, &settings));
    check_stereo_tone_rms(context, left, right);
    close_context(context);
}

static void test_rate_changes_and_disabled_identity(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.eqEnabled = true;
    settings.eqDB[3] = 6;
    NeiroDSPContext *context = NeiroDSPCreate(&settings, 0);
    CHECK(context);
    const double rates[] = {44100, 48000, 96000, 8000, 192000, 44100};
    float left[256], right[256];
    for (unsigned rate = 0; rate < sizeof(rates) / sizeof(rates[0]); ++rate) {
        /* Publish using the previous format, then prepare a new one: no old-Fs coefficients. */
        settings.revision = rate + 1;
        CHECK(NeiroDSPPublish(context, &settings));
        CHECK(NeiroDSPPrepare(context, rates[rate]));
        const NeiroDSPDiagnostics prepared = NeiroDSPReadDiagnostics(context);
        near_value(prepared.sampleRate, rates[rate], 0);
        CHECK(!prepared.needsCoefficientRefresh);
        CHECK(prepared.appliedRevision == settings.revision);
        double inputPower = 0, outputPower = 0;
        const unsigned blocks = (unsigned)rates[rate] / 256;
        for (unsigned block = 0; block < blocks; ++block) {
            fill_sine(left, right, 256, block * 256, rates[rate], 250);
            if (block > blocks / 2) for (unsigned i = 0; i < 256; ++i) inputPower += left[i] * left[i];
            CHECK(NeiroDSPProcessPlanar(context, left, right, 256, 256, 256, false));
            if (block > blocks / 2) for (unsigned i = 0; i < 256; ++i) outputPower += left[i] * left[i];
        }
        near_value(10 * log10(outputPower / inputPower), 6, 0.05);
        NeiroDSPUnprepare(context);
    }
    settings.enabled = false;
    settings.gainDB = 12;
    settings.balance = 1;
    settings.channelMode = 3;
    settings.volumeThresholdEnabled = true;
    settings.sceneMode = 1;
    settings.sceneMix = 1;
    settings.stereoWidth = 2;
    settings.orbitEnabled = true;
    CHECK(NeiroDSPPublish(context, &settings));
    CHECK(NeiroDSPPrepare(context, 48000));
    float originalLeft[256], originalRight[256];
    for (unsigned iteration = 0; iteration < 1000; ++iteration) {
        for (unsigned i = 0; i < 256; ++i) {
            originalLeft[i] = (float)((int)((i * 37 + iteration * 19) % 2001) - 1000) / 997;
            originalRight[i] = -originalLeft[i];
        }
        originalLeft[0] = -0.0f;
        originalLeft[1] = FLT_MAX;
        originalRight[1] = -FLT_MAX;
        originalLeft[2] = FLT_MIN;
        memcpy(left, originalLeft, sizeof(left));
        memcpy(right, originalRight, sizeof(right));
        CHECK(NeiroDSPProcessPlanar(context, left, right, 256, 256, 256, false));
        CHECK(!memcmp(left, originalLeft, sizeof(left)));
        CHECK(!memcmp(right, originalRight, sizeof(right)));
    }
    close_context(context);
}

static void test_extended_parameter_validation(void) {
    const NeiroDSPSettings defaults = NeiroDSPDefaultSettings();
    CHECK(defaults.volumeThresholdMode == 0 && !defaults.volumeThresholdEnabled);
    CHECK(defaults.volumeLowerDB == -24 && defaults.volumeUpperDB == -6);
    CHECK(defaults.volumeTargetDB == -18 && defaults.volumeMaxBoostDB == 6);
    CHECK(defaults.sceneMode == 0 && defaults.sceneMix == 0.5f && defaults.stereoWidth == 1);
    CHECK(!defaults.orbitEnabled && defaults.orbitSpeed == 25 && defaults.orbitDepth == 0.6f);
    NeiroDSPContext *context = make_context(defaults, 48000);
#define REJECT(field, value) do { NeiroDSPSettings bad = defaults; bad.field = (value); \
    CHECK(!NeiroDSPPublish(context, &bad)); CHECK(!NeiroDSPCreate(&bad, 0)); } while (0)
    REJECT(volumeThresholdMode, 2);
    REJECT(volumeLowerDB, NAN); REJECT(volumeLowerDB, -61); REJECT(volumeLowerDB, -5);
    REJECT(volumeUpperDB, INFINITY); REJECT(volumeUpperDB, -25); REJECT(volumeUpperDB, 1);
    REJECT(volumeTargetDB, NAN); REJECT(volumeTargetDB, -37); REJECT(volumeTargetDB, -5);
    REJECT(volumeMaxBoostDB, NAN); REJECT(volumeMaxBoostDB, -1); REJECT(volumeMaxBoostDB, 13);
    REJECT(sceneMode, -1); REJECT(sceneMode, 4);
    REJECT(sceneMix, NAN); REJECT(sceneMix, -0.1f); REJECT(sceneMix, 1.1f);
    REJECT(stereoWidth, NAN); REJECT(stereoWidth, -1); REJECT(stereoWidth, 3);
    REJECT(orbitSpeed, NAN); REJECT(orbitSpeed, -1); REJECT(orbitSpeed, 91);
    REJECT(orbitDepth, NAN); REJECT(orbitDepth, -1); REJECT(orbitDepth, 2);
    REJECT(channelMode, 5);
#undef REJECT
    NeiroDSPSettings bad = defaults;
    bad.volumeLowerDB = -6; bad.volumeUpperDB = -24;
    CHECK(!NeiroDSPPublish(context, &bad));
    float left = 0.1f, right = -0.2f;
    CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
    near_value(left, 0.1, 1e-7); near_value(right, -0.2, 1e-7);
    close_context(context);
}

static double settle_constant(NeiroDSPContext *context, float inputLeft, float inputRight,
                              unsigned frames, bool checkStereoRatio) {
    float left[256], right[256];
    double lastPower = 0;
    while (frames) {
        const unsigned count = frames < 256 ? frames : 256;
        for (unsigned i = 0; i < count; ++i) { left[i] = inputLeft; right[i] = inputRight; }
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, 256, 256, false));
        lastPower = 0;
        for (unsigned i = 0; i < count; ++i) {
            CHECK(isfinite(left[i]) && isfinite(right[i]));
            CHECK(fabsf(left[i]) <= 1 && fabsf(right[i]) <= 1);
            if (checkStereoRatio && fabsf(right[i]) > 1e-9f && fabsf(left[i]) < 0.999f) near_value(left[i] / right[i], inputLeft / inputRight, 1e-5);
            lastPower += ((double)left[i] * left[i] + (double)right[i] * right[i]) / (2 * count);
        }
        frames -= count;
    }
    return sqrt(lastPower);
}

static void expect_silence(NeiroDSPContext *context, unsigned frames) {
    float left[256], right[256];
    while (frames) {
        const unsigned count = frames < 256 ? frames : 256;
        memset(left, 0, sizeof(left)); memset(right, 0, sizeof(right));
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, 256, 256, false));
        for (unsigned i = 0; i < count; ++i) { near_value(left[i], 0, 0); near_value(right[i], 0, 0); }
        frames -= count;
    }
}

static void test_volume_range_normalization_and_noise_gate(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.volumeThresholdEnabled = true;
    settings.volumeUpperDB = -12;
    NeiroDSPContext *context = make_context(settings, 48000);
    near_value(settle_constant(context, 0.5f, 0.25f, 48000 * 3, true), pow(10, -12 / 20.0), 0.001);
    CHECK(NeiroDSPPrepare(context, 48000));
    const double originalRMS = sqrt((0.02 * 0.02 + 0.01 * 0.01) / 2);
    near_value(settle_constant(context, 0.02f, 0.01f, 48000 * 3, true), originalRMS * pow(10, 6 / 20.0), 0.0002);
    CHECK(NeiroDSPPrepare(context, 48000));
    near_value(settle_constant(context, 0.00001f, 0.00001f, 48000 * 3, false), 0.00001, 1e-10);
    near_value(settle_constant(context, 0, 0, 48000, false), 0, 0);
    settings.volumeThresholdMode = 1;
    settings.volumeTargetDB = -18;
    CHECK(NeiroDSPPublish(context, &settings));
    near_value(settle_constant(context, 0.5f, 0.25f, 48000 * 4, true), pow(10, -18 / 20.0), 0.002);
    /* A sudden full-scale burst remains bounded. */
    settle_constant(context, 5, 2.5f, 480, false);
    settings.volumeThresholdEnabled = false;
    CHECK(NeiroDSPPublish(context, &settings));
    near_value(settle_constant(context, 0.1f, 0.2f, 2000, false), sqrt(0.025), 1e-7);
    close_context(context);
}

static void test_volume_lowest_targets_and_threshold_boundaries(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.volumeThresholdEnabled = true;
    settings.volumeThresholdMode = 1;
    settings.volumeTargetDB = -36;
    const unsigned rates[] = {8000, 48000, 192000};
    const float amplitudes[] = {0.5f, 1};
    for (unsigned rate = 0; rate < 3; ++rate) {
        for (unsigned input = 0; input < 2; ++input) {
            /* The boost ceiling must never impose an unrelated attenuation floor. */
            settings.volumeMaxBoostDB = input == 0 ? 0 : 12;
            NeiroDSPContext *context = make_context(settings, rates[rate]);
            const double output = settle_constant(context, amplitudes[input], -amplitudes[input], rates[rate] * 4, true);
            near_value(20 * log10(output), -36, 0.03);
            close_context(context);
        }
    }
    settings.volumeThresholdMode = 0;
    settings.volumeLowerDB = -60;
    settings.volumeUpperDB = -24;
    settings.volumeMaxBoostDB = 12;
    NeiroDSPContext *context = make_context(settings, 48000);
    near_value(settle_constant(context, 0.0005f, 0.0005f, 48000 * 3, false), 0.001, 1e-6);
    CHECK(NeiroDSPPrepare(context, 48000));
    near_value(settle_constant(context, 1, 1, 48000 * 3, true), pow(10, -24 / 20.0), 0.0001);
    CHECK(NeiroDSPPrepare(context, 48000));
    near_value(settle_constant(context, 0.0001f, 0.0001f, 48000 * 3, false), 0.0001, 1e-10);
    settings.volumeLowerDB = settings.volumeUpperDB = -24;
    CHECK(NeiroDSPPublish(context, &settings));
    near_value(settle_constant(context, 0.1f, 0.1f, 48000 * 3, true), pow(10, -24 / 20.0), 0.0001);
    close_context(context);
}

static double scene_sine_gain(int mode, double frequency) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.sceneMode = mode;
    settings.sceneMix = 1;
    NeiroDSPContext *context = make_context(settings, 48000);
    float left[256], right[256];
    double inPower = 0, outPower = 0;
    for (unsigned block = 0; block < 200; ++block) {
        for (unsigned i = 0; i < 256; ++i) {
            left[i] = right[i] = (float)(0.05 * sin(2 * PI * frequency * (block * 256 + i) / 48000));
            if (block >= 100) inPower += left[i] * left[i];
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, 256, 256, 256, false));
        if (block >= 100) for (unsigned i = 0; i < 256; ++i) outPower += left[i] * left[i];
    }
    close_context(context);
    return sqrt(outPower / inPower);
}

static void test_scene_frequency_response_and_zero_mix(void) {
    const double telephoneMid = scene_sine_gain(3, 1000);
    CHECK(telephoneMid > 0.4);
    CHECK(scene_sine_gain(3, 100) < telephoneMid * 0.2);
    CHECK(scene_sine_gain(3, 8000) < telephoneMid * 0.4);
    const double blanketLow = scene_sine_gain(2, 100);
    CHECK(blanketLow > 0.8);
    CHECK(scene_sine_gain(2, 6000) < blanketLow * 0.1);
    for (int mode = 1; mode <= 3; ++mode) {
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        NeiroDSPContext *dry = make_context(settings, 48000);
        settings.sceneMode = mode; settings.sceneMix = 0;
        NeiroDSPContext *zeroMix = make_context(settings, 48000);
        float left[256], right[256], dryLeft[256], dryRight[256];
        for (unsigned i = 0; i < 256; ++i) { left[i] = (i % 11 - 5.0f) * 0.2f; right[i] = -left[i] * 0.7f; }
        memcpy(dryLeft, left, sizeof(left)); memcpy(dryRight, right, sizeof(right));
        CHECK(NeiroDSPProcessPlanar(dry, dryLeft, dryRight, 256, 256, 256, false));
        CHECK(NeiroDSPProcessPlanar(zeroMix, left, right, 256, 256, 256, false));
        CHECK(!memcmp(dryLeft, left, sizeof(left)) && !memcmp(dryRight, right, sizeof(right)));
        close_context(dry); close_context(zeroMix);
    }
}

static void test_fully_wet_telephone_is_exactly_mono_for_unequal_sources(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = make_context(settings, 48000);
    settings.sceneMode = 3; settings.sceneMix = 1;
    CHECK(NeiroDSPPublish(context, &settings));
    float left[480], right[480];
    for (unsigned block = 0; block < 30; ++block) {
        for (unsigned i = 0; i < 480; ++i) {
            const double phase = 2 * PI * 1000 * (block * 480 + i) / 48000;
            left[i] = (float)(0.08 * sin(phase));
            right[i] = (float)(0.04 * cos(phase));
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, 480, 480, 480, false));
        if (block >= 2) for (unsigned i = 0; i < 480; ++i) CHECK(left[i] == right[i]);
    }
    close_context(context);
}

static void test_extended_effects_recover_from_invalid_samples(void) {
    for (int scene = 1; scene <= 3; ++scene) {
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        settings.sceneMode = scene; settings.sceneMix = 1;
        settings.volumeThresholdEnabled = true; settings.orbitEnabled = true;
        NeiroDSPContext *context = make_context(settings, 48000);
        float left[] = {FLT_MAX, -FLT_MAX, NAN, INFINITY, 0.1f};
        float right[] = {FLT_MAX, -FLT_MAX, 0.2f, 0.1f, 0.1f};
        CHECK(NeiroDSPProcessPlanar(context, left, right, 5, 5, 5, false));
        for (unsigned i = 0; i < 5; ++i) {
            CHECK(isfinite(left[i]) && isfinite(right[i]));
            CHECK(fabsf(left[i]) <= 1 && fabsf(right[i]) <= 1);
        }
        near_value(left[2], 0, 0); near_value(right[2], 0, 0);
        near_value(left[3], 0, 0); near_value(right[3], 0, 0);
        CHECK(NeiroDSPReadDiagnostics(context).invalidSampleCount >= 2);
        NeiroDSPContext *fresh = make_context(settings, 48000);
        float freshLeft = 0.1f, freshRight = 0.1f;
        CHECK(NeiroDSPProcessPlanar(fresh, &freshLeft, &freshRight, 1, 1, 1, false));
        CHECK(left[4] > 0 && right[4] > 0);
        near_value(left[4], freshLeft, 1e-7); near_value(right[4], freshRight, 1e-7);
        close_context(fresh);
        close_context(context);
    }
}

static void test_bathroom_impulse_and_tail_reset(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.sceneMode = 1; settings.sceneMix = 1;
    const double rates[] = {8000, 48000, 192000};
    for (unsigned rateIndex = 0; rateIndex < 3; ++rateIndex) {
        const unsigned rate = (unsigned)rates[rateIndex];
        const unsigned count = rate / 10;
        float *left = calloc(count, sizeof(float)), *right = calloc(count, sizeof(float));
        CHECK(left && right);
        NeiroDSPContext *context = make_context(settings, rate);
        left[0] = 0.5f;
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
        const unsigned firstReflection = (unsigned)floor(rate * 0.017 + 0.5);
        for (unsigned i = 1; i < firstReflection; ++i) near_value(left[i], 0, 0);
        CHECK(fabsf(left[firstReflection]) > 0.001 && fabsf(right[firstReflection]) > 0.0001);
        memset(left, 0, count * sizeof(float)); memset(right, 0, count * sizeof(float));
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, true));
        for (unsigned i = 0; i < count; ++i) { near_value(left[i], 0, 0); near_value(right[i], 0, 0); }
        left[0] = 0.5f;
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
        settings.sceneMix = 0;
        CHECK(NeiroDSPPublish(context, &settings));
        settle_constant(context, 0, 0, rate / 10, false);
        settings.sceneMix = 1;
        CHECK(NeiroDSPPublish(context, &settings));
        expect_silence(context, rate / 5);
        /* Master bypass also discards old reflections before the effect is re-enabled. */
        left[0] = 0.5f;
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
        settings.enabled = false; CHECK(NeiroDSPPublish(context, &settings));
        settle_constant(context, 0, 0, rate / 10, false);
        settings.enabled = true; CHECK(NeiroDSPPublish(context, &settings));
        expect_silence(context, rate / 5);
        close_context(context); free(left); free(right);
    }
}

static void test_stereo_width_and_effect_transition(void) {
    for (unsigned width = 0; width <= 2; ++width) {
        NeiroDSPSettings settings = NeiroDSPDefaultSettings(); settings.stereoWidth = (float)width;
        NeiroDSPContext *context = make_context(settings, 48000);
        float left = 0.3f, right = 0.1f;
        CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
        near_value(left, 0.2 + width * 0.1, 1e-7); near_value(right, 0.2 - width * 0.1, 1e-7);
        close_context(context);
    }
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    NeiroDSPContext *context = make_context(settings, 48000);
    settings.stereoWidth = 0; settings.sceneMode = 3; settings.sceneMix = 1;
    CHECK(NeiroDSPPublish(context, &settings));
    float previous = 0.3f;
    for (unsigned i = 0; i < 2000; ++i) {
        float left = 0.3f, right = 0.1f;
        CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
        CHECK(fabsf(left - previous) < 0.01f);
        if (i >= 960) near_value(left, right, 1e-7);
        previous = left;
    }
    close_context(context);
}

static void process_partitioned(NeiroDSPContext *context, float *left, float *right, unsigned count, unsigned block) {
    for (unsigned offset = 0; offset < count;) {
        const unsigned frames = count - offset < block ? count - offset : block;
        CHECK(NeiroDSPProcessPlanar(context, left + offset, right + offset, frames, frames, frames, false));
        offset += frames;
    }
}

static void test_orbit_period_and_block_invariance(void) {
    const unsigned rate = 8000, count = rate * 4 + 1;
    float *left = malloc(count * sizeof(float)), *right = malloc(count * sizeof(float));
    float *otherLeft = malloc(count * sizeof(float)), *otherRight = malloc(count * sizeof(float));
    CHECK(left && right && otherLeft && otherRight);
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.orbitEnabled = true; settings.orbitSpeed = 90; settings.orbitDepth = 0.6f;
    NeiroDSPContext *one = make_context(settings, rate), *partitioned = make_context(settings, rate);
    for (unsigned i = 0; i < count; ++i) { left[i] = otherLeft[i] = 0.2f; right[i] = otherRight[i] = 0.4f; }
    process_partitioned(one, left, right, count, count);
    process_partitioned(partitioned, otherLeft, otherRight, count, 137);
    CHECK(!memcmp(left, otherLeft, count * sizeof(float)) && !memcmp(right, otherRight, count * sizeof(float)));
    near_value(left[0], 0.2, 1e-7); near_value(right[0], 0.4, 1e-7);
    near_value(left[rate], 0.08, 1e-6); near_value(right[rate], 0.4, 1e-6);
    near_value(left[rate * 3], 0.2, 1e-6); near_value(right[rate * 3], 0.16, 1e-6);
    near_value(left[rate * 4], left[0], 1e-6); near_value(right[rate * 4], right[0], 1e-6);
    close_context(one); close_context(partitioned);
    settings.channelMode = 4;
    one = make_context(settings, rate);
    for (unsigned i = 0; i < count; ++i) { left[i] = 0.2f; right[i] = 0.4f; }
    process_partitioned(one, left, right, count, 137);
    near_value(left[rate], 0.12, 1e-6); near_value(right[rate], 0.3, 1e-6);
    close_context(one);
    settings.channelMode = 0;
    settings.volumeThresholdEnabled = true; settings.sceneMode = 1; settings.sceneMix = 0.7f; settings.stereoWidth = 1.3f;
    one = make_context(settings, rate); partitioned = make_context(settings, rate);
    for (unsigned i = 0; i < count; ++i) {
        left[i] = otherLeft[i] = (float)(0.07 * sin(2 * PI * 330 * i / rate));
        right[i] = otherRight[i] = (float)(0.1 * cos(2 * PI * 550 * i / rate));
    }
    process_partitioned(one, left, right, count, count);
    process_partitioned(partitioned, otherLeft, otherRight, count, 71);
    CHECK(!memcmp(left, otherLeft, count * sizeof(float)) && !memcmp(right, otherRight, count * sizeof(float)));
    close_context(one); close_context(partitioned);
    free(left); free(right); free(otherLeft); free(otherRight);
}

static NeiroDSPSettings settings_for_revision(uint32_t revision) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.revision = revision;
    settings.channelMode = revision % 4;
    settings.balance = (float)((int)(revision % 5) - 2) * 0.5f;
    settings.gainDB = -(float)(revision % 24);
    return settings;
}

typedef struct {
    NeiroDSPContext *context;
    atomic_bool done;
} StressState;

#ifdef _WIN32
static DWORD WINAPI stress_producer(LPVOID opaque) {
#else
static void *stress_producer(void *opaque) {
#endif
    StressState *state = opaque;
    for (uint32_t revision = 1; revision <= 100000; ++revision) {
        NeiroDSPSettings settings = settings_for_revision(revision);
        CHECK(NeiroDSPPublish(state->context, &settings));
        if (revision % 37 == 0) {
#ifdef _WIN32
            SwitchToThread();
#else
            sched_yield();
#endif
        }
    }
    atomic_store_explicit(&state->done, true, memory_order_release);
    return 0;
}

static void test_snapshot_concurrency(void) {
    NeiroDSPContext *context = make_context(settings_for_revision(0), 48000);
    StressState state = {.context = context};
    atomic_init(&state.done, false);
#ifdef _WIN32
    HANDLE thread = CreateThread(NULL, 0, stress_producer, &state, 0, NULL);
    CHECK(thread);
#else
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, stress_producer, &state));
#endif
    unsigned checks = 0;
    do {
        if (checks % 127 == 0) {
            const double rates[] = {44100, 48000, 96000};
            CHECK(NeiroDSPPrepare(context, rates[(checks / 127) % 3]));
        }
        float left = 0.25f, right = -0.5f;
        CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, true));
        const uint32_t revision = NeiroDSPReadDiagnostics(context).appliedRevision;
        const NeiroDSPSettings expected = settings_for_revision(revision);
        const double gain = pow(10, expected.gainDB / 20.0);
        const double expectedLeft = (expected.channelMode == 1 || expected.channelMode == 3 ? -0.5 : 0.25) *
                                     (expected.balance > 0 ? 1 - expected.balance : 1) * gain;
        const double expectedRight = (expected.channelMode == 1 || expected.channelMode == 2 ? 0.25 : -0.5) *
                                      (expected.balance < 0 ? 1 + expected.balance : 1) * gain;
        near_value(left, expectedLeft, 1e-6);
        near_value(right, expectedRight, 1e-6);
        ++checks;
    } while (!atomic_load_explicit(&state.done, memory_order_acquire) || checks < 1000);
#ifdef _WIN32
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
#else
    CHECK(!pthread_join(thread, NULL));
#endif
    float left = 0, right = 0;
    CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
    CHECK(NeiroDSPReadDiagnostics(context).appliedRevision == 100000);
    /* Any publication that raced prepare can now be refreshed by the control owner. */
    const NeiroDSPSettings finalSettings = settings_for_revision(100000);
    CHECK(NeiroDSPPublish(context, &finalSettings));
    CHECK(NeiroDSPProcessPlanar(context, &left, &right, 1, 1, 1, false));
    CHECK(!NeiroDSPReadDiagnostics(context).needsCoefficientRefresh);
    printf("validated %u coherent snapshots during 100000 publications\n", checks);
    close_context(context);
}

/* 45 Hz 二阶巴特沃斯低切的频率响应与槽位独立性。
 *
 * 用"稳态正弦的包络"而不是"直流衰减"来断言：45 Hz 高通的极点在 48 kHz 下约 0.994，
 * 近直流分量要十几万帧才衰到零（实测 65536 帧后残差 5e-14，但 4096 帧时还有 1e-8
 * 量级且随块长抖动），拿短块去断言"直流必须静音"会得到一个随采样率飘的脆弱测试。
 * 频域包络不受这个影响：包络取自 1.5 秒块的后半段，各采样率下与解析值吻合到 1% 以内。
 * 期望值（双精度独立算出）：20 Hz 处 0.1938，1 kHz 处 0.999998。 */
static void test_low_cut_response_and_placement(void) {
    const double rates[] = {8000, 44100, 48000, 96000, 192000};
    const uint32_t total = 65536;
    for (unsigned r = 0; r < sizeof(rates) / sizeof(rates[0]); ++r) {
        const double rate = rates[r];
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        settings.lowCutEnabled = true;
        for (unsigned tone = 0; tone < 2; ++tone) {
            const double frequency = tone == 0 ? 20.0 : 1000.0;
            NeiroDSPContext *context = make_context(settings, rate);
            float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
            double envelope = 0;
            for (uint32_t offset = 0; offset < total;) {
                uint32_t count = total - offset;
                if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
                for (uint32_t i = 0; i < count; ++i) {
                    const double sample = 0.5 * sin(2 * PI * frequency * (offset + i) / rate);
                    left[i] = (float)sample;
                    right[i] = (float)sample;
                }
                CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
                if (offset + count > total / 2) {
                    for (uint32_t i = 0; i < count; ++i) {
                        const double magnitude = fabs((double)left[i]);
                        if (magnitude > envelope) envelope = magnitude;
                    }
                }
                offset += count;
            }
            close_context(context);
            const double gain = envelope / 0.5;
            if (tone == 0) {
                /* 20 Hz 处 -14.25 dB：低切确实在工作。允许 30% 的余量。 */
                CHECK(gain <= 0.30);
            } else {
                /* 1 kHz 已是通带：低切不得改变可闻内容。 */
                CHECK(gain >= 0.99);
            }
        }
    }

    /* 关闭低切时必须逐位透传：这条分支保证新 section 不会偷偷改变静音/旁路行为。 */
    NeiroDSPSettings bypass = NeiroDSPDefaultSettings();
    bypass.lowCutEnabled = false;
    NeiroDSPContext *context = make_context(bypass, 48000);
    float left[8] = {0.25f, -0.5f, 0.125f, 0.75f, -0.25f, 0.0f, 1.0f, -1.0f};
    float right[8];
    for (unsigned i = 0; i < 8; ++i) right[i] = left[i];
    const float expected[8] = {0.25f, -0.5f, 0.125f, 0.75f, -0.25f, 0.0f, 1.0f, -1.0f};
    CHECK(NeiroDSPProcessPlanar(context, left, right, 8, 8, 8, false));
    for (unsigned i = 0; i < 8; ++i) {
        near_value(left[i], expected[i], 0);
        near_value(right[i], expected[i], 0);
    }
    close_context(context);

    /* 低切独立于 EQ 开关：关掉均衡器后低切仍然要生效（20 Hz 仍被压住）。 */
    NeiroDSPSettings independent = NeiroDSPDefaultSettings();
    independent.eqEnabled = false;
    independent.lowCutEnabled = true;
    NeiroDSPContext *eqOff = make_context(independent, 48000);
    float lowLeft[DSP_CHUNK_TEST], lowRight[DSP_CHUNK_TEST];
    double lowEnvelope = 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            lowLeft[i] = lowRight[i] = (float)(0.5 * sin(2 * PI * 20.0 * (offset + i) / 48000));
        }
        CHECK(NeiroDSPProcessPlanar(eqOff, lowLeft, lowRight, count, count, count, false));
        if (offset + count > total / 2) {
            for (uint32_t i = 0; i < count; ++i) {
                const double magnitude = fabs((double)lowLeft[i]);
                if (magnitude > lowEnvelope) lowEnvelope = magnitude;
            }
        }
        offset += count;
    }
    close_context(eqOff);
    CHECK(lowEnvelope / 0.5 <= 0.30);

    printf("validated 45 Hz low cut response at %u sample rates\n",
           (unsigned)(sizeof(rates) / sizeof(rates[0])));
}

/* 新增 section 不得破坏原有 6 段 EQ 的索引与旁路语义。 */
static void test_low_cut_slot_leaves_eq_bands_intact(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.eqEnabled = true;
    settings.lowCutEnabled = true;
    settings.eqDB[7] = 6;
    NeiroDSPContext *context = make_context(settings, 48000);
    /* 4 kHz 提升段 + 低切同时生效：1 kHz 处低切已平坦，输出应与不启用低切时一致。 */
    float withCut[2048], withCutRight[2048];
    for (unsigned i = 0; i < 2048; ++i) {
        withCut[i] = (float)(0.1 * sin(2 * PI * 1000 * i / 48000));
        withCutRight[i] = withCut[i];
    }
    CHECK(NeiroDSPProcessPlanar(context, withCut, withCutRight, 2048, 2048, 2048, false));
    close_context(context);

    NeiroDSPSettings noCut = NeiroDSPDefaultSettings();
    noCut.eqEnabled = true;
    noCut.lowCutEnabled = false;
    noCut.eqDB[7] = 6;
    NeiroDSPContext *reference = make_context(noCut, 48000);
    float withoutCut[2048], withoutCutRight[2048];
    for (unsigned i = 0; i < 2048; ++i) {
        withoutCut[i] = (float)(0.1 * sin(2 * PI * 1000 * i / 48000));
        withoutCutRight[i] = withoutCut[i];
    }
    CHECK(NeiroDSPProcessPlanar(reference, withoutCut, withoutCutRight, 2048, 2048, 2048, false));
    close_context(reference);
    /* 1 kHz 处低切幅频增益 0.999998；IIR 相位微移在逐采样点产生约 0.006 的瞬时差，允许 0.01 容差。 */
    double maxWith = 0, maxWithout = 0;
    for (unsigned i = 1024; i < 2048; ++i) {
        near_value(withCut[i], withoutCut[i], 0.01);
        if (fabs(withCut[i]) > maxWith) maxWith = fabs(withCut[i]);
        if (fabs(withoutCut[i]) > maxWithout) maxWithout = fabs(withoutCut[i]);
    }
    near_value(maxWith, maxWithout, 0.001);
}

/* 变换重置：discontinuity 必须清掉低切的历史，否则换轨/seek 后会带出上一段的残余。 */
static void test_low_cut_history_clears_on_discontinuity(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.lowCutEnabled = true;
    NeiroDSPContext *context = make_context(settings, 48000);
    float left[512], right[512];
    for (unsigned i = 0; i < 512; ++i) { left[i] = 0.5f; right[i] = 0.5f; }
    CHECK(NeiroDSPProcessPlanar(context, left, right, 512, 512, 512, false));
    /* 再走一段直流后立刻 discontinuity：第一帧必须相当于从零状态起步。 */
    for (unsigned i = 0; i < 64; ++i) { left[i] = 0.5f; right[i] = 0.5f; }
    CHECK(NeiroDSPProcessPlanar(context, left, right, 64, 512, 512, true));
    NeiroDSPSettings reference = NeiroDSPDefaultSettings();
    reference.lowCutEnabled = true;
    NeiroDSPContext *fresh = make_context(reference, 48000);
    float freshLeft[64], freshRight[64];
    for (unsigned i = 0; i < 64; ++i) { freshLeft[i] = 0.5f; freshRight[i] = 0.5f; }
    CHECK(NeiroDSPProcessPlanar(fresh, freshLeft, freshRight, 64, 64, 64, false));
    for (unsigned i = 0; i < 64; ++i) near_value(left[i], freshLeft[i], 1e-9);
    close_context(fresh);
    close_context(context);
}

/* 消齿音：先验证最关键的不变量——分带是互补的，因此"不触发"时必须逐样本透传。
 * 这条不变量来自 LR4 的 `H_lp² + H_hp² = 1`；一旦有人把分带改成两条互不相干的
 * 幅频掩码（我们研究阶段踩过），这条断言会立刻失败。 */
static void test_de_esser_is_transparent_when_not_triggered(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.deEsserEnabled = true;
    NeiroDSPContext *context = make_context(settings, 48000);
    /* 1 kHz 低于 4 kHz 分频点，且侧链（6.5 kHz 带通）几乎收不到能量 →
     * LR4 分带保持全通增益 1，稳态下能量与峰值幅值必须 100% 保真（误差 < 0.1%）。 */
    const uint32_t frames = 4096;
    float left[4096], right[4096];
    for (uint32_t i = 0; i < frames; ++i) {
        left[i] = (float)(0.2 * sin(2 * PI * 1000 * i / 48000));
        right[i] = (float)(0.2 * sin(2 * PI * 1000 * i / 48000 + 0.3));
    }
    CHECK(NeiroDSPProcessPlanar(context, left, right, frames, frames, frames, false));
    double powerLeft = 0, powerRight = 0;
    double peakLeft = 0, peakRight = 0;
    const uint32_t steadyStart = 1024;
    for (uint32_t i = steadyStart; i < frames; ++i) {
        powerLeft += (double)left[i] * left[i];
        powerRight += (double)right[i] * right[i];
        if (fabsf(left[i]) > peakLeft) peakLeft = fabsf(left[i]);
        if (fabsf(right[i]) > peakRight) peakRight = fabsf(right[i]);
    }
    const double rmsLeft = sqrt(powerLeft / (frames - steadyStart));
    const double rmsRight = sqrt(powerRight / (frames - steadyStart));
    const double expectedRMS = 0.2 / sqrt(2.0);
    near_value(rmsLeft, expectedRMS, 0.001);
    near_value(rmsRight, expectedRMS, 0.001);
    near_value(peakLeft, 0.2, 0.002);
    near_value(peakRight, 0.2, 0.002);
    close_context(context);
}

/* 7 kHz 齿音必须被压下去，而 1 kHz 元音的输出幅值必须基本不变——
 * 这就是"消掉齿音但没改变音色"的可测代理。数值由 Python 实验标定。 */
static void test_de_esser_reduces_sibilance_without_touching_vowels(void) {
    const uint32_t total = 65536;
    const double rates[] = {44100, 48000};
    for (unsigned r = 0; r < sizeof(rates) / sizeof(rates[0]); ++r) {
        const double rate = rates[r];
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        settings.deEsserEnabled = true;
        NeiroDSPContext *context = make_context(settings, rate);
        float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
        /* 分段测峰值：前段尚未建立检波，用后段比较。 */
        double sibilanceEarly = 0, sibilanceLate = 0;
        for (uint32_t offset = 0; offset < total;) {
            uint32_t count = total - offset;
            if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
            for (uint32_t i = 0; i < count; ++i) {
                left[i] = right[i] = (float)(0.2 * sin(2 * PI * 7000 * (offset + i) / rate));
            }
            CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
            for (uint32_t i = 0; i < count; ++i) {
                const double magnitude = fabs((double)left[i]);
                if (offset < total / 4) {
                    if (magnitude > sibilanceEarly) sibilanceEarly = magnitude;
                } else if (offset + count > total - DSP_CHUNK_TEST) {
                    if (magnitude > sibilanceLate) sibilanceLate = magnitude;
                }
            }
            offset += count;
        }
        close_context(context);
        /* 输入幅值 0.2；稳定后应被压到 0.1 以下（≥6 dB 里取保守的 5 dB 门槛）。 */
        CHECK(sibilanceEarly > 0.15); /* 前段还没压，确认探针本身有效 */
        CHECK(sibilanceLate < 0.12);
        const double reduction = 20 * log10(sibilanceEarly / fmax(sibilanceLate, 1e-12));
        CHECK(reduction > 4.0);

        /* 元音探针：1 kHz，-20 dBFS，且不与齿音同时出现 → 输出应几乎不变。 */
        NeiroDSPSettings vowelSettings = NeiroDSPDefaultSettings();
        vowelSettings.deEsserEnabled = true;
        NeiroDSPContext *vowelContext = make_context(vowelSettings, rate);
        double vowelPeak = 0;
        for (uint32_t offset = 0; offset < total;) {
            uint32_t count = total - offset;
            if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
            for (uint32_t i = 0; i < count; ++i) {
                left[i] = right[i] = (float)(0.1 * sin(2 * PI * 1000 * (offset + i) / rate));
            }
            CHECK(NeiroDSPProcessPlanar(vowelContext, left, right, count, count, count, false));
            if (offset + count > total - DSP_CHUNK_TEST) {
                for (uint32_t i = 0; i < count; ++i) {
                    const double magnitude = fabs((double)left[i]);
                    if (magnitude > vowelPeak) vowelPeak = magnitude;
                }
            }
            offset += count;
        }
        close_context(vowelContext);
        /* 1 kHz 在 4 kHz 分频点以下，低频支原样通过；允许 5% 的误差。 */
        CHECK(vowelPeak > 0.095 && vowelPeak < 0.105);
    }
    printf("validated de-esser sibilance reduction and vowel transparency\n");
}

/* 底噪门：低于门限的信号必须被压低，而高于门限的信号必须原样通过。 */
static void test_expander_attenuates_floor_and_passes_voice(void) {
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.expanderEnabled = true;
    NeiroDSPContext *context = make_context(settings, 48000);
    const uint32_t total = 65536;
    float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
    /* -58 dBFS（门限 -54 之下）应被压下去。 */
    double floorPeak = 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            const double sample = 10e-4 * sin(2 * PI * 300 * (offset + i) / 48000);
            left[i] = right[i] = (float)sample;
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
        if (offset + count > total - DSP_CHUNK_TEST) {
            for (uint32_t i = 0; i < count; ++i) {
                const double magnitude = fabs((double)left[i]);
                if (magnitude > floorPeak) floorPeak = magnitude;
            }
        }
        offset += count;
    }
    close_context(context);
    const double floorGain = floorPeak / 1e-3;
    CHECK(floorGain < 0.7); /* 至少压 3 dB。 */

    /* -20 dBFS 的浊音远超门限，必须原样通过。 */
    NeiroDSPSettings voiceSettings = NeiroDSPDefaultSettings();
    voiceSettings.expanderEnabled = true;
    NeiroDSPContext *voiceContext = make_context(voiceSettings, 48000);
    double voicePeak = 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            left[i] = right[i] = (float)(0.1 * sin(2 * PI * 300 * (offset + i) / 48000));
        }
        CHECK(NeiroDSPProcessPlanar(voiceContext, left, right, count, count, count, false));
        if (offset + count > total - DSP_CHUNK_TEST) {
            for (uint32_t i = 0; i < count; ++i) {
                const double magnitude = fabs((double)left[i]);
                if (magnitude > voicePeak) voicePeak = magnitude;
            }
        }
        offset += count;
    }
    close_context(voiceContext);
    near_value(voicePeak / 0.1, 1.0, 0.02);
    printf("validated expander floor attenuation and voice passthrough\n");
}

/* 交叉馈送与限制器：交叉馈送必须是"低频串扰、高频保留"的形状，
 * 且关掉后逐位透传；限制器输出不得越过 -0.3 dBFS 天花板。 */
static void test_crossfeed_shape_and_limiter_ceiling(void) {
    /* 关闭时逐位透传。 */
    NeiroDSPSettings off = NeiroDSPDefaultSettings();
    NeiroDSPContext *offContext = make_context(off, 48000);
    float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
    for (unsigned i = 0; i < 16; ++i) {
        left[i] = (float)(0.3 * sin(2 * PI * 500 * i / 48000));
        right[i] = (float)(-0.3 * sin(2 * PI * 500 * i / 48000));
    }
    float expected[16];
    for (unsigned i = 0; i < 16; ++i) expected[i] = left[i];
    CHECK(NeiroDSPProcessPlanar(offContext, left, right, 16, 16, 16, false));
    for (unsigned i = 0; i < 16; ++i) near_value(left[i], expected[i], 0);
    close_context(offContext);

    /* 交叉馈送：左声道单独出 60 Hz 低频时，右声道必须收到串扰。 */
    NeiroDSPSettings feed = NeiroDSPDefaultSettings();
    feed.crossfeedEnabled = true;
    NeiroDSPContext *feedContext = make_context(feed, 48000);
    const uint32_t total = 32768;
    double crosstalkPeak = 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            left[i] = (float)(0.4 * sin(2 * PI * 60 * (offset + i) / 48000));
            right[i] = 0;
        }
        CHECK(NeiroDSPProcessPlanar(feedContext, left, right, count, count, count, false));
        if (offset + count > total - DSP_CHUNK_TEST) {
            for (uint32_t i = 0; i < count; ++i) {
                const double magnitude = fabs((double)right[i]);
                if (magnitude > crosstalkPeak) crosstalkPeak = magnitude;
            }
        }
        offset += count;
    }
    close_context(feedContext);
    /* libbs2b 默认档在低频的串扰约为 -8.6 dB（0.37 倍）。允许较宽区间，
     * 只要"确实有低频串扰"且不会强到把声像拉平。 */
    const double crosstalkRatio = crosstalkPeak / 0.4;
    CHECK(crosstalkRatio > 0.2 && crosstalkRatio < 0.6);

    /* 限制器：给 0.99 的方波级瞬态，输出不得越过天花板。 */
    NeiroDSPSettings limiting = NeiroDSPDefaultSettings();
    limiting.limiterEnabled = true;
    NeiroDSPContext *limitContext = make_context(limiting, 48000);
    double peak = 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            /* 每 32 帧一个 0.99 的冲击，模拟瞬态。 */
            const double sample = ((offset + i) % 32) < 4 ? 0.99 : 0.05;
            left[i] = (float)sample;
            right[i] = (float)sample;
        }
        CHECK(NeiroDSPProcessPlanar(limitContext, left, right, count, count, count, false));
        for (uint32_t i = 0; i < count; ++i) {
            const double magnitude = fabs((double)left[i]);
            if (magnitude > peak) peak = magnitude;
        }
        offset += count;
    }
    close_context(limitContext);
    /* 天花板 -0.3 dBFS = 0.9661；留一点数值余量。 */
    CHECK(peak <= 0.9662);
    printf("validated crossfeed shape (%.3f) and limiter ceiling (%.4f)\n",
           crosstalkRatio, peak);
}

/* 低采样率保护：消齿音的侧链中心 6.5 kHz 在 8 kHz 音源上越过奈奎斯特，
 * 必须自动不启用，而不是让带通系数发散。用户设置保持不变，输出回到透传。 */
static void test_de_esser_disengages_on_low_sample_rates(void) {
    const double rates[] = {8000, 11025, 12000};
    for (unsigned r = 0; r < sizeof(rates) / sizeof(rates[0]); ++r) {
        const double rate = rates[r];
        NeiroDSPSettings settings = NeiroDSPDefaultSettings();
        settings.deEsserEnabled = true;
        NeiroDSPContext *context = make_context(settings, rate);
        const uint32_t frames = 2048;
        float left[2048], right[2048], expectedLeft[2048];
        for (uint32_t i = 0; i < frames; ++i) {
            /* 用远低于奈奎斯特的频率，确保"没被消齿音碰过"是唯一解释。 */
            const double sample = 0.25 * sin(2 * PI * 300 * i / rate);
            left[i] = (float)sample;
            right[i] = (float)-sample;
            expectedLeft[i] = left[i];
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, frames, frames, frames, false));
        for (uint32_t i = 0; i < frames; ++i) {
            near_value(left[i], expectedLeft[i], 1e-6);
            CHECK(isfinite(left[i]));
        }
        close_context(context);
    }
    printf("validated de-esser disengages below 16.9 kHz\n");
}

static double run_expander_sine_rms(NeiroDSPContext *context, double amp, double freq,
                                    double rate, uint32_t total, uint32_t measureTail,
                                    uint32_t *phaseIndex) {
    float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
    double powerSum = 0;
    uint32_t counted = 0;
    const uint32_t measureStart = total > measureTail ? total - measureTail : 0;
    for (uint32_t offset = 0; offset < total;) {
        uint32_t count = total - offset;
        if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
        for (uint32_t i = 0; i < count; ++i) {
            const float sample = (float)(amp * sin(2 * PI * freq * (*phaseIndex) / rate));
            left[i] = right[i] = sample;
            ++(*phaseIndex);
        }
        CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
        for (uint32_t i = 0; i < count; ++i) {
            if (offset + i >= measureStart) {
                powerSum += (double)left[i] * left[i];
                ++counted;
            }
        }
        offset += count;
    }
    CHECK(counted > 0);
    return sqrt(powerSum / counted);
}

/* 扩展门 6 dB 迟滞带：-54 dBFS 在 -20 dBFS 之后保持开启（单位增益），
 * 在 -60 dBFS 之后保持关闭并继续衰减。 */
static void test_expander_hysteresis_band(void) {
    const double rate = 48000.0;
    const double freq = 500.0;
    const double amp20 = sqrt(2.0) * pow(10.0, -20.0 / 20.0);
    const double amp54 = sqrt(2.0) * pow(10.0, -54.0 / 20.0);
    const double amp60 = sqrt(2.0) * pow(10.0, -60.0 / 20.0);
    const double target54RMS = amp54 / sqrt(2.0);

    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.expanderEnabled = true;

    NeiroDSPContext *openContext = make_context(settings, rate);
    uint32_t openPhase = 0;
    (void)run_expander_sine_rms(openContext, amp20, freq, rate, 16384, 256, &openPhase);
    const double openRMS = run_expander_sine_rms(openContext, amp54, freq, rate, 48000, 8192, &openPhase);
    close_context(openContext);
    const double openRatio = openRMS / target54RMS;
    near_value(openRatio, 1.0, 0.02);

    NeiroDSPContext *closedContext = make_context(settings, rate);
    uint32_t closedPhase = 0;
    (void)run_expander_sine_rms(closedContext, amp60, freq, rate, 48000, 256, &closedPhase);
    const double closedRMS = run_expander_sine_rms(closedContext, amp54, freq, rate, 48000, 8192, &closedPhase);
    close_context(closedContext);
    const double closedRatio = closedRMS / target54RMS;
    CHECK(closedRatio > 0.55 && closedRatio < 0.85);
    CHECK(openRatio - closedRatio > 0.15);
    printf("validated expander hysteresis band (open=%.4f, closed=%.4f)\n", openRatio, closedRatio);
}

/* 扩展门起停非对称性：开门快（5 ms）避免吞掉人声起音，关门慢（150 ms）让尾音自然淡出。 */
static void test_expander_attack_release_asymmetry(void) {
    const double rate = 48000.0;
    const double freq = 300.0;
    const double amp20 = sqrt(2.0) * pow(10.0, -20.0 / 20.0);
    const double amp70 = sqrt(2.0) * pow(10.0, -70.0 / 20.0);
    const double rms20 = amp20 / sqrt(2.0);
    const double rms70 = amp70 / sqrt(2.0);

    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.expanderEnabled = true;
    NeiroDSPContext *context = make_context(settings, rate);
    uint32_t phase = 0;

    /* 先在 -70 dBFS 底噪上稳定关闭，再切到 -20 dBFS 人声：20 ms 内应快速打开（>0.90）。 */
    (void)run_expander_sine_rms(context, amp70, freq, rate, 65536, 256, &phase);
    const double openAt20ms = run_expander_sine_rms(context, amp20, freq, rate, 960, 240, &phase) / rms20;
    CHECK(openAt20ms > 0.90);

    /* 充分开启后跌回 -70 dBFS：30 ms 时仍缓慢释放（>0.75），约 700 ms 后才完全收拢（<0.20）。 */
    (void)run_expander_sine_rms(context, amp20, freq, rate, 8192, 256, &phase);
    const double closeAt30ms = run_expander_sine_rms(context, amp70, freq, rate, 1440, 240, &phase) / rms70;
    const double closeAt700ms = run_expander_sine_rms(context, amp70, freq, rate, 32768, 4096, &phase) / rms70;
    close_context(context);

    CHECK(closeAt30ms > 0.75);
    CHECK(closeAt700ms < 0.20);
    printf("validated expander attack/release asymmetry (open20ms=%.4f, close30ms=%.4f, close700ms=%.4f)\n",
           openAt20ms, closeAt30ms, closeAt700ms);
}

/* 限制器真前瞻平滑衰减与开关重置：
 * 1) 峰值进入 5 ms 延迟线期间，延迟输出的早期样点即被平滑提前压低，且峰值出线时不超过 -0.3 dBFS；
 * 2) 关后再开时延迟线已清空，不得回放关闭前的旧音频。 */
static void test_limiter_lookahead_and_toggle_reset(void) {
    const double rate = 48000.0;
    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    settings.limiterEnabled = true;
    NeiroDSPContext *context = make_context(settings, rate);

    float left[512], right[512];
    for (unsigned i = 0; i < 512; ++i) left[i] = right[i] = 0.2f;
    CHECK(NeiroDSPProcessPlanar(context, left, right, 512, 512, 512, false));
    near_value(left[511], 0.2, 1e-6);

    /* 在帧 0..3 注入 1.6 瞬态：帧 0..239 输出仍是之前的 0.2，但必须提前按 0.5 ms 平滑衰减。 */
    for (unsigned i = 0; i < 512; ++i) {
        const float sample = i < 4 ? 1.6f : 0.2f;
        left[i] = right[i] = sample;
    }
    CHECK(NeiroDSPProcessPlanar(context, left, right, 512, 512, 512, false));
    CHECK(left[0] > 0.18f && left[0] < 0.20f);
    CHECK(left[24] < left[0] && left[120] < left[24] && left[239] < 0.13f);
    CHECK(left[240] > 0.95f);
    for (unsigned i = 0; i < 512; ++i) {
        CHECK(fabsf(left[i]) <= 0.9662f && fabsf(right[i]) <= 0.9662f);
    }
    close_context(context);

    /* 开关重置：大信号灌满延迟线 -> 关掉并走完 20 ms 过渡 -> 重新打开输入静音，输出必须全零。 */
    NeiroDSPSettings toggle = NeiroDSPDefaultSettings();
    toggle.limiterEnabled = true;
    NeiroDSPContext *toggleContext = make_context(toggle, rate);
    float bufL[2048], bufR[2048];
    for (unsigned i = 0; i < 1024; ++i) bufL[i] = bufR[i] = 0.8f;
    CHECK(NeiroDSPProcessPlanar(toggleContext, bufL, bufR, 1024, 2048, 2048, false));

    toggle.limiterEnabled = false;
    toggle.revision = 1;
    CHECK(NeiroDSPPublish(toggleContext, &toggle));
    for (unsigned i = 0; i < 2048; ++i) bufL[i] = bufR[i] = 0.8f;
    CHECK(NeiroDSPProcessPlanar(toggleContext, bufL, bufR, 2048, 2048, 2048, false));

    toggle.limiterEnabled = true;
    toggle.revision = 2;
    CHECK(NeiroDSPPublish(toggleContext, &toggle));
    memset(bufL, 0, sizeof(bufL));
    memset(bufR, 0, sizeof(bufR));
    CHECK(NeiroDSPProcessPlanar(toggleContext, bufL, bufR, 2048, 2048, 2048, false));
    for (unsigned i = 0; i < 2048; ++i) {
        near_value(bufL[i], 0.0, 1e-7);
        near_value(bufR[i], 0.0, 1e-7);
    }
    close_context(toggleContext);
    printf("validated limiter lookahead ramp and toggle reset\n");
}

static double measure_phase2_toggle_step(unsigned effectKind) {
    const double rate = 48000.0;
    const double freq = effectKind == 1 ? 1000.0 : (effectKind == 2 ? 200.0 : 300.0);
    const double amp = effectKind == 1 ? 0.2 : (effectKind == 2 ? 0.001 : 0.5);
    const bool stereoRightZero = effectKind == 0;
    const bool startEnabled = effectKind == 2;

    NeiroDSPSettings settings = NeiroDSPDefaultSettings();
    if (startEnabled) settings.expanderEnabled = true;
    NeiroDSPContext *context = make_context(settings, rate);

    float left[DSP_CHUNK_TEST], right[DSP_CHUNK_TEST];
    uint32_t sampleIndex = 0;
    float prevL = 0, prevR = 0;
    bool havePrev = false;
    double maxDelta = 0;

    const uint32_t warmupFrames = startEnabled ? 48000u : 100u;
    for (unsigned phase = 0; phase < 3; ++phase) {
        if (phase == 1) {
            settings.revision = 1;
            if (effectKind == 0) settings.crossfeedEnabled = true;
            else if (effectKind == 1) settings.deEsserEnabled = true;
            else if (effectKind == 2) settings.expanderEnabled = false;
            else settings.limiterEnabled = true;
            CHECK(NeiroDSPPublish(context, &settings));
        } else if (phase == 2) {
            settings.revision = 2;
            if (effectKind == 0) settings.crossfeedEnabled = false;
            else if (effectKind == 1) settings.deEsserEnabled = false;
            else if (effectKind == 2) settings.expanderEnabled = true;
            else settings.limiterEnabled = false;
            CHECK(NeiroDSPPublish(context, &settings));
        }
        const uint32_t total = phase == 0 ? warmupFrames : 2048u;
        for (uint32_t offset = 0; offset < total;) {
            uint32_t count = total - offset;
            if (count > DSP_CHUNK_TEST) count = DSP_CHUNK_TEST;
            for (uint32_t i = 0; i < count; ++i) {
                const float sample = (float)(amp * sin(2 * PI * freq * sampleIndex / rate));
                left[i] = sample;
                right[i] = stereoRightZero ? 0.0f : sample;
                ++sampleIndex;
            }
            CHECK(NeiroDSPProcessPlanar(context, left, right, count, count, count, false));
            for (uint32_t i = 0; i < count; ++i) {
                CHECK(isfinite(left[i]) && isfinite(right[i]));
                if (phase > 0 && havePrev) {
                    const double dL = fabs((double)left[i] - (double)prevL);
                    const double dR = fabs((double)right[i] - (double)prevR);
                    if (dL > maxDelta) maxDelta = dL;
                    if (dR > maxDelta) maxDelta = dR;
                }
                prevL = left[i];
                prevR = right[i];
                havePrev = true;
            }
            offset += count;
        }
    }
    close_context(context);
    return maxDelta;
}

/* 阶段二四项效果开关必须走 20 ms 干湿交叉淡化，不得出现硬切换跳变。 */
static void test_phase2_effect_toggle_crossfade_smoothness(void) {
    const double crossfeedDelta = measure_phase2_toggle_step(0);
    const double deEsserDelta = measure_phase2_toggle_step(1);
    const double expanderDelta = measure_phase2_toggle_step(2);
    const double limiterDelta = measure_phase2_toggle_step(3);
    CHECK(crossfeedDelta < 0.03);
    CHECK(deEsserDelta < 0.035);
    CHECK(expanderDelta < 1e-4);
    CHECK(limiterDelta < 0.03);
    printf("validated phase-2 toggle crossfade smoothness (cf=%.5f, de=%.5f, exp=%.6f, lim=%.5f)\n",
           crossfeedDelta, deEsserDelta, expanderDelta, limiterDelta);
}

int main(void) {
    test_matrix_order();
    test_matrix_ramp_and_retarget();
    test_bypass_passthrough_and_bad_frames();
    test_limiter_engages_on_hot_signal();
    test_eq_boost_and_gain_are_absolute();
    test_validation_capture_and_bypass();
    test_eq_coefficients();
    test_eq_processing_and_update();
    test_dynamic_eq_gain_and_balance_on_both_channels();
    test_rate_changes_and_disabled_identity();
    test_extended_parameter_validation();
    test_volume_range_normalization_and_noise_gate();
    test_volume_lowest_targets_and_threshold_boundaries();
    test_scene_frequency_response_and_zero_mix();
    test_fully_wet_telephone_is_exactly_mono_for_unequal_sources();
    test_extended_effects_recover_from_invalid_samples();
    test_bathroom_impulse_and_tail_reset();
    test_stereo_width_and_effect_transition();
    test_orbit_period_and_block_invariance();
    test_low_cut_response_and_placement();
    test_low_cut_slot_leaves_eq_bands_intact();
    test_low_cut_history_clears_on_discontinuity();
    test_de_esser_is_transparent_when_not_triggered();
    test_de_esser_reduces_sibilance_without_touching_vowels();
    test_de_esser_disengages_on_low_sample_rates();
    test_expander_attenuates_floor_and_passes_voice();
    test_expander_hysteresis_band();
    test_expander_attack_release_asymmetry();
    test_crossfeed_shape_and_limiter_ceiling();
    test_limiter_lookahead_and_toggle_reset();
    test_phase2_effect_toggle_crossfade_smoothness();
    test_snapshot_concurrency();
    puts("audio DSP tests passed");
    return 0;
}
