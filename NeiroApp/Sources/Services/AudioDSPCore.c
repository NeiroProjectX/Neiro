#include "AudioDSPCore.h"

#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifndef paramErr
#define paramErr (-50)
#endif
#ifndef memFullErr
#define memFullErr (-108)
#endif

#ifdef __APPLE__
#include <Accelerate/Accelerate.h>
#endif

#define DSP_CHUNK 256u
#define DSP_HISTORY 9600u /* 50 ms at the maximum accepted 192 kHz rate. */
#define DSP_SCENE_DELAY 19200u /* 100 ms at the maximum accepted 192 kHz rate; allocated with the context. */
#define SLOT_MASK 3u
#define SLOT_DIRTY 4u
#define DSP_PI 3.14159265358979323846264338327950288
/* 低切的截止频率。45 Hz 低于人声基频与 ASMR 素材的有效下限，只清掉耳机听不到的
 * 次声与直流漂移，不碰任何可闻内容。 */
#define DSP_LOW_CUT_HZ 45.0

/* 前瞻砖墙限制器。天花板留 0.3 dB 余量给采样间峰值与后续重采样，避免解码端削波；
 * 前瞻 5 ms 足够跟住人声与贴合音效的瞬态，又不会把整体延迟做到可感知的量级。 */
#define DSP_LIMITER_CEILING 0.966050878 /* -0.3 dBFS = 10^(-0.3/20)。 */
#define DSP_LIMITER_LOOKAHEAD_MS 5.0
/* 前瞻窗口按 192 kHz 的 5 ms 分配：帧数上限固定，实际帧数在 prepare 时按采样率算，
 * 于是实时线程不需要任何分配。 */
#define DSP_LIMITER_WINDOW_MAX 960u
#define DSP_LIMITER_ATTACK_MS 0.5
#define DSP_LIMITER_RELEASE_MS 150.0

/* BS2B 交叉馈送。参数与 libbs2b 的默认档一致（fcut = 700 Hz、feed = 4.5 dB）：
 * 这是 Boris Mikhaylov 参考实现的默认值，被广泛用作"温和降疲劳"的起点。 */
#define DSP_CROSSFEED_CUT_HZ 700.0
#define DSP_CROSSFEED_LEVEL_DB 4.5

/* 动态消齿音。参数由 Python 数值实验标定（见 TempFiles/neiro_dsp_sim/phase2_deesser.py）：
 * 7 kHz 探针（-14 dBFS）被压 4.54 dB，而 1 kHz 元音探针（-20 dBFS）输出变化 0.00 dB
 * ——这就是"消掉齿音但没改变音色"的可测代理。
 * 分带用 LR4（两级同系数巴特沃斯级联），满足 `H_lp² + H_hp² = 1`：
 * 关掉消齿音时 `low + high` 必须逐样本等于原信号，这条不变量写在 C 测试里。 */
#define DSP_DEESSER_SPLIT_HZ 4000.0
#define DSP_DEESSER_SIDE_HZ 6500.0
#define DSP_DEESSER_SIDE_Q 2.0
#define DSP_DEESSER_DETECTOR_MS 2.0
#define DSP_DEESSER_ATTACK_MS 1.0
#define DSP_DEESSER_RELEASE_MS 80.0
#define DSP_DEESSER_MAX_REDUCTION_DB 6.0
/* -30 dBFS：7 kHz 齿音探针的侧链是 -23.4 dB，元音 1 kHz 探针是 -45.1 dB，
 * 门限落在中间才是选择性的。实测 -25 以上完全不触发、-20 只压 2.1 dB。 */
#define DSP_DEESSER_THRESHOLD_DB (-30.0)

/* 底噪扩展门。参数由 Python 数值实验标定（phase2_expander.py）：
 * -54 dBFS 门限在 -58 dBFS 底噪上给出 4.78 dB 衰减，同时把 -45 dBFS 呼吸的
 * 最小增益变化限制在 2.26 dB；迟滞从 0 提到 6 dB 把开合次数从 3630/10s 降到 14/10s。 */
#define DSP_EXPANDER_THRESHOLD_DB (-54.0)
#define DSP_EXPANDER_RATIO 2.0
#define DSP_EXPANDER_DETECTOR_MS 1.0
#define DSP_EXPANDER_ATTACK_MS 5.0
#define DSP_EXPANDER_RELEASE_MS 150.0
#define DSP_EXPANDER_HYSTERESIS_DB 6.0
/* 上限 30 dB：实测在 -58 dBFS 底噪上只需要约 5–8 dB，但上限留足余量，
 * 这样门限附近更低的素材（例如 -70 dBFS 的数字静音）也能被压下去，
 * 而不是因为上限太小留下可闻的底噪。 */
#define DSP_EXPANDER_MAX_ATTENUATION_DB 30.0

enum {
    FX_VOLUME_WET, FX_LOWER, FX_UPPER, FX_TARGET, FX_MAX_BOOST,
    FX_BATHROOM, FX_BLANKET, FX_TELEPHONE, FX_WIDTH, FX_ORBIT_DEPTH, FX_ORBIT_SPEED,
    FX_CROSSFEED_WET, FX_LIMITER_WET, FX_DEESSER_WET, FX_EXPANDER_WET,
    FX_COUNT
};

typedef struct {
    NeiroDSPSettings settings;
    float matrix[4];
    double coefficients[NEIRO_DSP_COEFFICIENT_COUNT];
    double coefficientRate;
    uint32_t unsupportedMask;
    float effects[FX_COUNT];
} ParameterSnapshot;

typedef struct {
    float highInput[2][2];
    float highOutput[2][2];
    float lowOutput[2][2];
} SceneFilterState;

typedef struct {
    bool identity;
#ifdef __APPLE__
    vDSP_biquadm_Setup setup;
#else
    /* Portable verification backend. Apple production always uses Accelerate. */
    double delay[2][NEIRO_DSP_EQ_SECTIONS][2];
    double coefficients[NEIRO_DSP_COEFFICIENT_COUNT];
#endif
} EQBank;

/* 直接 II 型转置单级双二阶，用于消齿音的分带与检波、扩展门的检波。
 * 与 EQBank 分开：EQ 走 vDSP 矩阵批量处理，这几条是逐样本递归的辅助路径，
 * 系数固定、只在 prepare 时算一次，热路径上没有除法也没有分配。 */
typedef struct {
    double b0, b1, b2, a1, a2;
    double z1, z2;
} EdgeBiquad;

/* 消齿音：LR4 分带的低通 + 高通各两级（级联两次得到 4 阶陡度），
 * 再加一条 6.5 kHz 侧链带通。`low + high` 必须逐样本等于输入。 */
typedef struct {
    EdgeBiquad low[2][2];
    EdgeBiquad high[2][2];
    EdgeBiquad side[2];
    double detector;
    double gain;
    double detectorSmooth;
    double attack;
    double release;
    double threshold;
} DeEsserState;

/* 底噪扩展门：单条检波双二阶（低通与去直流），带迟滞状态与平滑增益。 */
typedef struct {
    EdgeBiquad detector[2];
    double envelope;
    double gain;
    double smooth;
    double attack;
    double release;
    bool open;
} ExpanderState;

struct NeiroDSPContext {
    ParameterSnapshot slots[3];
    unsigned writeIndex; /* Producer-owned. */
    unsigned readIndex;  /* Audio-lane-owned. */
    atomic_uint middle;

    EQBank banks[2];
    double targetCoefficients[NEIRO_DSP_COEFFICIENT_COUNT];
    double activeCoefficients[NEIRO_DSP_COEFFICIENT_COUNT];
    double transitionCoefficients[NEIRO_DSP_COEFFICIENT_COUNT];
    unsigned activeBank;
    uint32_t eqFadeRemaining;
    uint32_t eqFadeLength;
    uint32_t eqCooldown;
    bool prepared;
    double sampleRate;
    float matrix[4];
    float targetMatrix[4];
    float rampStartMatrix[4];
    float wet;
    float targetWet;
    float rampStartWet;
    uint32_t rampRemaining;
    uint32_t rampLength;

    float effects[FX_COUNT];
    float targetEffects[FX_COUNT];
    float startEffects[FX_COUNT];
    uint32_t effectRampRemaining;
    uint32_t effectRampLength;
    int32_t volumeMode;
    double rmsFastPower;
    double rmsSlowPower;
    double rmsFastAlpha;
    double rmsSlowAlpha;
    double gainAttack[2];
    double gainRelease[2];
    double automaticGain;
    bool noiseGateOpen;
    double orbitPhase;
    bool effectsBypassed;
    SceneFilterState sceneFilters[3];
    bool sceneActive[3];
    float sceneHighAlpha[3];
    float sceneLowAlpha[3];
    float sceneDelay[2][DSP_SCENE_DELAY];
    uint32_t sceneDelayIndex;
    uint32_t sceneDelayCount;
    uint32_t sceneTapFrames[4];

    float history[2][DSP_HISTORY];
    uint32_t historyIndex;
    uint32_t historyCount;
    uint32_t historyLength;

    /* 前瞻砖墙限制器。延迟线与单调峰值队列固定分配上限，`limiterLookahead` 在 prepare 时按采样率
     * 缩小；连续运行期间只推进索引，实时线程不做任何分配。 */
    float limiterLeft[DSP_LIMITER_WINDOW_MAX];
    float limiterRight[DSP_LIMITER_WINDOW_MAX];
    double limiterPeakVal[DSP_LIMITER_WINDOW_MAX];
    uint64_t limiterPeakPos[DSP_LIMITER_WINDOW_MAX];
    uint32_t limiterIndex;
    uint32_t limiterLookahead;
    uint32_t limiterDequeHead;
    uint32_t limiterDequeCount;
    uint64_t limiterSampleCount;
    double limiterEnvelope;
    double limiterAttack;
    double limiterRelease;
    bool limiterActive;

    /* BS2B 交叉馈送：每声道一条低通与一条高提升滤波器，都是单极点递归，
     * 没有延迟缓冲，因此换轨时只需清零六个递归状态。 */
    double crossfeedLowState[2];
    double crossfeedHighState[2];
    double crossfeedHighInput[2];
    double crossfeedLowA0;
    double crossfeedLowB1;
    double crossfeedHighA0;
    double crossfeedHighA1;
    double crossfeedHighB1;
    double crossfeedGain;
    bool crossfeedActive;

    float input[2][DSP_CHUNK];
    float filtered[2][DSP_CHUNK];
    float alternate[2][DSP_CHUNK];
    unsigned char invalid[DSP_CHUNK];

    DeEsserState deEsser;
    bool deEsserActive;
    ExpanderState expander;
    bool expanderActive;

    float *captureLeft;
    float *captureRight;
    uint32_t captureCapacity;
    atomic_uint capturedFrames;
    atomic_uint processCount;
    atomic_uint processedFrames;
    atomic_uint limitedFrames;
    atomic_uint appliedRevision;
    atomic_uint formatStatus;
    atomic_int sourceError;
    atomic_uint invalidSampleCount;
    atomic_uint invalidBufferCount;
    atomic_uint unsupportedEQMask;
    atomic_uint outputPeakBits;
    atomic_uint_fast64_t sampleRateBits;
    atomic_bool needsCoefficientRefresh;
    atomic_bool finalized;
    atomic_bool tapCreated;
};

static uint64_t double_bits(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static double bits_double(uint64_t bits) {
    double value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static uint32_t float_bits(float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static float bits_float(uint32_t bits) {
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static bool valid_rate(double rate) {
    return isfinite(rate) && rate >= 8000.0 && rate <= 192000.0;
}

/* 前向声明：`reset_effect_history` 清历史时统一调用各效果的 reset 辅助函数。 */
static void crossfeed_reset(NeiroDSPContext *context);
static void limiter_reset(NeiroDSPContext *context);
static void de_esser_reset(NeiroDSPContext *context);
static void expander_reset(NeiroDSPContext *context);

static void identity_coefficients(double coefficients[NEIRO_DSP_COEFFICIENT_COUNT]) {    memset(coefficients, 0, sizeof(double) * NEIRO_DSP_COEFFICIENT_COUNT);
    for (unsigned section = 0; section < NEIRO_DSP_EQ_SECTIONS; ++section) {
        coefficients[section * 5] = 1;
    }
}

/* 与 identity_coefficients 的期望值逐项比较，供 configure_bank 的旁路判定使用。 */
static bool is_identity_coefficients(const double coefficients[NEIRO_DSP_COEFFICIENT_COUNT]) {
    for (unsigned i = 0; i < NEIRO_DSP_COEFFICIENT_COUNT; ++i) {
        if (coefficients[i] != (i % 5 == 0 ? 1 : 0)) return false;
    }
    return true;
}

/* 十段 EQ 频点（31 Hz 到 16 kHz 倍频程分布）。
 * 31 Hz 与 60 Hz 采用低搁架滤波器，16 kHz 采用高搁架，其余为峰型。 */
enum { EQ_BAND_PEAKING, EQ_BAND_LOW_SHELF, EQ_BAND_HIGH_SHELF };

static const double kEQFrequencies[NEIRO_DSP_EQ_BANDS] =
    {31, 60, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};
static const int kEQBandKinds[NEIRO_DSP_EQ_BANDS] =
    {EQ_BAND_LOW_SHELF, EQ_BAND_LOW_SHELF, EQ_BAND_PEAKING, EQ_BAND_PEAKING, EQ_BAND_PEAKING,
     EQ_BAND_PEAKING, EQ_BAND_PEAKING, EQ_BAND_PEAKING, EQ_BAND_PEAKING, EQ_BAND_HIGH_SHELF};
/* 峰型滤波器的 Q。相邻段在 ±1 倍频程内会互相叠起来，Q = 1 时 10 段会叠出明显过量，
 * 所以取 0.9（略宽于 1 但重叠可控）；31/60 Hz 两个低搁架的叠加以 S = 0.7 收窄，
 * 避免低频在 30–60 Hz 区间被抬两次。 */
static const double kEQPeakingQ = 0.9;
static const double kEQShelfSlope = 0.7;

/* 二阶 Butterworth 高通，cookbook 直写形式并按 a0 归一化。
 * 用双精度算系数：8 kHz 采样率下 45 Hz 的 omega 很小，单精度会明显丢有效位数。 */
static void compute_low_cut(double sampleRate, double *out) {
    const double omega = 2 * DSP_PI * DSP_LOW_CUT_HZ / sampleRate;
    const double c = cos(omega);
    const double s = sin(omega);
    const double alpha = s * sqrt(2.0) / 2; /* Q = 1/sqrt(2)。 */
    const double a0 = 1 + alpha;
    out[0] = (1 + c) / 2 / a0;
    out[1] = -(1 + c) / a0;
    out[2] = (1 + c) / 2 / a0;
    out[3] = -2 * c / a0;
    out[4] = (1 - alpha) / a0;
}

bool NeiroDSPComputeEQ(const float *gains, double sampleRate,
                       double *coefficients, uint32_t *unsupportedMask) {
    if (!gains || !coefficients || !valid_rate(sampleRate)) return false;
    for (unsigned i = 0; i < NEIRO_DSP_EQ_BANDS; ++i) {
        if (!isfinite(gains[i]) || gains[i] < -12 || gains[i] > 12) return false;
    }
    uint32_t mask = 0;
    identity_coefficients(coefficients);
    for (unsigned band = 0; band < NEIRO_DSP_EQ_BANDS; ++band) {
        if (kEQFrequencies[band] >= 0.45 * sampleRate) {
            mask |= 1u << band;
            continue;
        }
        if (gains[band] == 0) continue; /* Exact identity, including float rounding. */
        const double A = pow(10.0, gains[band] / 40.0);
        const double omega = 2 * DSP_PI * kEQFrequencies[band] / sampleRate;
        const double c = cos(omega);
        const double s = sin(omega);
        double b0, b1, b2, a0, a1, a2;
        if (kEQBandKinds[band] != EQ_BAND_PEAKING) {
            const double alpha = s * kEQShelfSlope / 2;
            const double t = 2 * sqrt(A) * alpha;
            if (kEQBandKinds[band] == EQ_BAND_LOW_SHELF) {
                b0 = A * ((A + 1) - (A - 1) * c + t);
                b1 = 2 * A * ((A - 1) - (A + 1) * c);
                b2 = A * ((A + 1) - (A - 1) * c - t);
                a0 = (A + 1) + (A - 1) * c + t;
                a1 = -2 * ((A - 1) + (A + 1) * c);
                a2 = (A + 1) + (A - 1) * c - t;
            } else {
                b0 = A * ((A + 1) + (A - 1) * c + t);
                b1 = -2 * A * ((A - 1) + (A + 1) * c);
                b2 = A * ((A + 1) + (A - 1) * c - t);
                a0 = (A + 1) - (A - 1) * c + t;
                a1 = 2 * ((A - 1) - (A + 1) * c);
                a2 = (A + 1) - (A - 1) * c - t;
            }
        } else {
            const double alpha = s / (2 * kEQPeakingQ);
            b0 = 1 + alpha * A;
            b1 = -2 * c;
            b2 = 1 - alpha * A;
            a0 = 1 + alpha / A;
            a1 = -2 * c;
            a2 = 1 - alpha / A;
        }
        double *out = coefficients + band * 5;
        out[0] = b0 / a0;
        out[1] = b1 / a0;
        out[2] = b2 / a0;
        out[3] = a1 / a0;
        out[4] = a2 / a0;
    }
    if (unsupportedMask) *unsupportedMask = mask;
    return true;
}

/* 六段 → 十段的增益搬运。旧频点 [60,250,1k,4k,8k,16k] 恰好是十段表
 * [31,60,125,250,500,1k,2k,4k,8k,16k] 的下标 1,3,5,7,8,9，因此原地搬过去
 * 不改变曲线形状，新频点补零。映射表放在这里，与 kEQFrequencies 同源，
 * 避免 Swift 侧再手写一份可能漂移的下标表。 */
static const unsigned kEQLegacyBandTargets[6] = {1, 3, 5, 7, 8, 9};

void NeiroDSPMigrateEQGains(const float *legacyGains, float *migratedGains) {
    if (!legacyGains || !migratedGains) return;
    for (unsigned band = 0; band < NEIRO_DSP_EQ_BANDS; ++band) migratedGains[band] = 0;
    for (unsigned legacy = 0; legacy < 6; ++legacy) {
        migratedGains[kEQLegacyBandTargets[legacy]] = legacyGains[legacy];
    }
}

void NeiroDSPSetEQGains(NeiroDSPSettings *settings, const float *gains, uint32_t count) {
    if (!settings || !gains) return;
    for (unsigned band = 0; band < NEIRO_DSP_EQ_BANDS; ++band) {
        settings->eqDB[band] = band < count ? gains[band] : 0;
    }
}

NeiroDSPSettings NeiroDSPDefaultSettings(void) {    NeiroDSPSettings settings = {0};
    settings.enabled = true;
    settings.volumeThresholdMode = 0;
    settings.volumeLowerDB = -24;
    settings.volumeUpperDB = -6;
    settings.volumeTargetDB = -18;
    settings.volumeMaxBoostDB = 6;
    settings.sceneMix = 0.5f;
    settings.stereoWidth = 1;
    settings.orbitSpeed = 25;
    settings.orbitDepth = 0.6f;
    return settings;
}

static bool in_range(float value, float lower, float upper) {
    return isfinite(value) && value >= lower && value <= upper;
}

static bool valid_settings(const NeiroDSPSettings *settings) {
    if (!settings || !isfinite(settings->balance) || settings->balance < -1 || settings->balance > 1 ||
        settings->channelMode < 0 || settings->channelMode > 4 ||
        !isfinite(settings->gainDB) || settings->gainDB < -24 || settings->gainDB > 12) return false;
    if (settings->volumeThresholdMode < 0 || settings->volumeThresholdMode > 1 ||
        !in_range(settings->volumeLowerDB, -60, -6) ||
        !in_range(settings->volumeUpperDB, -24, 0) ||
        settings->volumeLowerDB > settings->volumeUpperDB ||
        !in_range(settings->volumeTargetDB, -36, -6) ||
        !in_range(settings->volumeMaxBoostDB, 0, 12) ||
        settings->sceneMode < 0 || settings->sceneMode > 3 ||
        !in_range(settings->sceneMix, 0, 1) || !in_range(settings->stereoWidth, 0, 2) ||
        !in_range(settings->orbitSpeed, 0, 90) || !in_range(settings->orbitDepth, 0, 1)) return false;
    for (unsigned i = 0; i < NEIRO_DSP_EQ_BANDS; ++i) {
        if (!isfinite(settings->eqDB[i]) || settings->eqDB[i] < -12 || settings->eqDB[i] > 12) return false;
    }
    return true;
}

static bool make_snapshot(ParameterSnapshot *snapshot, const NeiroDSPSettings *settings, double rate) {
    if (!valid_settings(settings)) return false;
    memset(snapshot, 0, sizeof(*snapshot));
    snapshot->settings = *settings;
    const float gain = powf(10.0f, settings->gainDB / 20.0f);
    const float left = gain * (settings->balance > 0 ? 1 - settings->balance : 1);
    const float right = gain * (settings->balance < 0 ? 1 + settings->balance : 1);
    if (settings->channelMode == 4) {
        snapshot->matrix[0] = snapshot->matrix[1] = left * 0.5f;
        snapshot->matrix[2] = snapshot->matrix[3] = right * 0.5f;
    } else {
        snapshot->matrix[settings->channelMode == 1 || settings->channelMode == 3 ? 1 : 0] = left;
        snapshot->matrix[settings->channelMode == 1 || settings->channelMode == 2 ? 2 : 3] = right;
    }
    snapshot->effects[FX_VOLUME_WET] = settings->volumeThresholdEnabled ? 1 : 0;
    snapshot->effects[FX_LOWER] = powf(10, settings->volumeLowerDB / 20);
    snapshot->effects[FX_UPPER] = powf(10, settings->volumeUpperDB / 20);
    snapshot->effects[FX_TARGET] = powf(10, settings->volumeTargetDB / 20);
    snapshot->effects[FX_MAX_BOOST] = powf(10, settings->volumeMaxBoostDB / 20);
    if (settings->sceneMode) snapshot->effects[FX_BATHROOM + settings->sceneMode - 1] = settings->sceneMix;
    snapshot->effects[FX_WIDTH] = settings->stereoWidth;
    snapshot->effects[FX_ORBIT_DEPTH] = settings->orbitEnabled ? settings->orbitDepth : 0;
    snapshot->effects[FX_ORBIT_SPEED] = settings->orbitSpeed;
    snapshot->effects[FX_CROSSFEED_WET] = settings->crossfeedEnabled ? 1 : 0;
    snapshot->effects[FX_LIMITER_WET] = settings->limiterEnabled ? 1 : 0;
    snapshot->effects[FX_DEESSER_WET] = settings->deEsserEnabled ? 1 : 0;
    snapshot->effects[FX_EXPANDER_WET] = settings->expanderEnabled ? 1 : 0;
    identity_coefficients(snapshot->coefficients);
    if (valid_rate(rate)) {
        const float flat[NEIRO_DSP_EQ_BANDS] = {0};
        NeiroDSPComputeEQ(settings->eqEnabled ? settings->eqDB : flat, rate,
                          snapshot->coefficients, &snapshot->unsupportedMask);
        /* 低切排在用户 EQ 之前：EQ 首段是 60 Hz 低搁架，若把低切放在它后面，搁架提升
         * 会被高通重新削掉，两段在 45–60 Hz 重叠处还会叠出一个凹陷。先清次声再让用户
         * 的搁架作用于干净信号，两条曲线互不干扰。
         * 位置独立于 eqEnabled：低切是单独的开关，不应该因为关掉均衡器就失效。 */
        if (settings->lowCutEnabled) {
            compute_low_cut(rate, snapshot->coefficients + NEIRO_DSP_SECTION_LOW_CUT * 5);
        }
        snapshot->coefficientRate = rate;
    }
    return true;
}

#ifdef __APPLE__
static void interleave_coefficients(const double source[NEIRO_DSP_COEFFICIENT_COUNT],
                                    double output[NEIRO_DSP_COEFFICIENT_COUNT * 2]) {
    for (unsigned i = 0; i < NEIRO_DSP_COEFFICIENT_COUNT; ++i) {
        output[i * 2] = source[i];
        output[i * 2 + 1] = source[i];
    }
}
#endif

static void reset_bank(EQBank *bank) {
#ifdef __APPLE__
    vDSP_biquadm_ResetState(bank->setup);
#else
    memset(bank->delay, 0, sizeof(bank->delay));
#endif
}

static void configure_bank(EQBank *bank, const double coefficients[NEIRO_DSP_COEFFICIENT_COUNT]) {
    bank->identity = is_identity_coefficients(coefficients);
#ifdef __APPLE__
    /* Update one section/channel at a time: the five-value cookbook order is unambiguous. */
    for (unsigned section = 0; section < NEIRO_DSP_EQ_SECTIONS; ++section) {
        for (unsigned channel = 0; channel < 2; ++channel) {
            vDSP_biquadm_SetCoefficientsDouble(bank->setup, coefficients + section * 5,
                                              section, channel, 1, 1);
        }
    }
#else
    memcpy(bank->coefficients, coefficients, sizeof(bank->coefficients));
#endif
    reset_bank(bank);
}

static void filter_bank(EQBank *bank, const float *left, const float *right,
                         float *outLeft, float *outRight, uint32_t count) {
    if (bank->identity) {
        memcpy(outLeft, left, count * sizeof(float));
        memcpy(outRight, right, count * sizeof(float));
        return;
    }
#ifdef __APPLE__
    const float *input[2] = {left, right};
    float *output[2] = {outLeft, outRight};
    vDSP_biquadm(bank->setup, input, 1, output, 1, count);
#else
    const float *input[2] = {left, right};
    float *output[2] = {outLeft, outRight};
    for (unsigned channel = 0; channel < 2; ++channel) {
        for (uint32_t frame = 0; frame < count; ++frame) {
            double sample = input[channel][frame];
            for (unsigned band = 0; band < NEIRO_DSP_EQ_SECTIONS; ++band) {
                const double *b = bank->coefficients + band * 5;
                double *d = bank->delay[channel][band];
                const double value = b[0] * sample + d[0];
                d[0] = b[1] * sample - b[3] * value + d[1];
                d[1] = b[2] * sample - b[4] * value;
                /* Flush numerical tails in this reference backend. */
                if (fabs(d[0]) < DBL_MIN) d[0] = 0;
                if (fabs(d[1]) < DBL_MIN) d[1] = 0;
                sample = value;
            }
            output[channel][frame] = (float)sample;
        }
    }
#endif
}

NeiroDSPContext *NeiroDSPCreate(const NeiroDSPSettings *settings, uint32_t captureCapacity) {
    if (!valid_settings(settings) || captureCapacity > 1920000u) return NULL;
    NeiroDSPContext *context = calloc(1, sizeof(*context));
    if (!context) return NULL;
    atomic_init(&context->middle, 1);
    atomic_init(&context->capturedFrames, 0);
    atomic_init(&context->processCount, 0);
    atomic_init(&context->processedFrames, 0);
    atomic_init(&context->limitedFrames, 0);
    atomic_init(&context->appliedRevision, 0);
    atomic_init(&context->formatStatus, NeiroDSPFormatUnknown);
    atomic_init(&context->sourceError, 0);
    atomic_init(&context->invalidSampleCount, 0);
    atomic_init(&context->invalidBufferCount, 0);
    atomic_init(&context->unsupportedEQMask, 0);
    atomic_init(&context->outputPeakBits, 0);
    atomic_init(&context->sampleRateBits, 0);
    atomic_init(&context->needsCoefficientRefresh, false);
    atomic_init(&context->finalized, false);
    atomic_init(&context->tapCreated, false);
    if (!atomic_is_lock_free(&context->middle) || !atomic_is_lock_free(&context->sourceError) ||
        !atomic_is_lock_free(&context->sampleRateBits) || !atomic_is_lock_free(&context->finalized)) {
        free(context);
        return NULL;
    }
    context->writeIndex = 2;
    make_snapshot(&context->slots[0], settings, 0);
    context->slots[1] = context->slots[0];
    context->slots[2] = context->slots[0];
    double identity[NEIRO_DSP_COEFFICIENT_COUNT];
    identity_coefficients(identity);
#ifdef __APPLE__
    double interleaved[NEIRO_DSP_COEFFICIENT_COUNT * 2];
    interleave_coefficients(identity, interleaved);
    for (unsigned i = 0; i < 2; ++i) {
        context->banks[i].setup = vDSP_biquadm_CreateSetup(interleaved, NEIRO_DSP_EQ_SECTIONS, 2);
        if (!context->banks[i].setup) {
            NeiroDSPDestroy(context);
            return NULL;
        }
    }
#endif
    configure_bank(&context->banks[0], identity);
    configure_bank(&context->banks[1], identity);
    if (captureCapacity) {
        context->captureLeft = calloc(captureCapacity, sizeof(float));
        context->captureRight = calloc(captureCapacity, sizeof(float));
        if (!context->captureLeft || !context->captureRight) {
            NeiroDSPDestroy(context);
            return NULL;
        }
        context->captureCapacity = captureCapacity;
    }
    return context;
}

bool NeiroDSPPublish(NeiroDSPContext *context, const NeiroDSPSettings *settings) {
    if (!context || atomic_load_explicit(&context->finalized, memory_order_acquire)) return false;
    const double rate = bits_double(atomic_load_explicit(&context->sampleRateBits, memory_order_acquire));
    if (!make_snapshot(&context->slots[context->writeIndex], settings, rate)) return false;
    unsigned previous = atomic_exchange_explicit(&context->middle, context->writeIndex | SLOT_DIRTY,
                                                  memory_order_acq_rel);
    context->writeIndex = previous & SLOT_MASK;
    return true;
}

static bool consume_parameters(NeiroDSPContext *context) {
    if (!(atomic_load_explicit(&context->middle, memory_order_acquire) & SLOT_DIRTY)) return false;
    unsigned previous = atomic_exchange_explicit(&context->middle, context->readIndex, memory_order_acq_rel);
    context->readIndex = previous & SLOT_MASK;
    return true;
}

static uint32_t frames_for_ms(double rate, double milliseconds) {
    return (uint32_t)fmax(1, floor(rate * milliseconds / 1000.0 + 0.5));
}

static void clear_history(NeiroDSPContext *context) {
    context->historyIndex = 0;
    context->historyCount = 0;
}

static void clear_scene(NeiroDSPContext *context, unsigned scene) {
    memset(&context->sceneFilters[scene], 0, sizeof(SceneFilterState));
    context->sceneActive[scene] = false;
    if (scene == 0) {
        /* Invalidate old delay samples without clearing a large buffer on the audio lane. */
        context->sceneDelayIndex = 0;
        context->sceneDelayCount = 0;
    }
}

static void reset_effect_history(NeiroDSPContext *context) {
    for (unsigned scene = 0; scene < 3; ++scene) clear_scene(context, scene);
    context->rmsFastPower = context->rmsSlowPower = 0;
    context->automaticGain = 1;
    context->noiseGateOpen = false;
    context->orbitPhase = 0;
    crossfeed_reset(context);
    limiter_reset(context);
    de_esser_reset(context);
    expander_reset(context);
}

/* BS2B 交叉馈送的系数与 libbs2b 的 init() 逐行对应，便于对照参考实现核对。
 * 低通负责"对侧低频串扰"（决定方向感），高提升负责补回本侧高频，使总响度不塌。 */
static void prepare_crossfeed(NeiroDSPContext *context) {
    const double rate = context->sampleRate;
    const double level = DSP_CROSSFEED_LEVEL_DB;
    const double lowGainDB = level * -5.0 / 6.0 - 3.0;
    const double highGainDB = level / 6.0 - 3.0;
    const double lowGain = pow(10.0, lowGainDB / 20.0);
    const double highGain = 1.0 - pow(10.0, highGainDB / 20.0);
    const double highCut = DSP_CROSSFEED_CUT_HZ * pow(2.0, (lowGainDB - 20.0 * log10(highGain)) / 12.0);
    const double lowX = exp(-2.0 * DSP_PI * DSP_CROSSFEED_CUT_HZ / rate);
    context->crossfeedLowA0 = lowGain * (1.0 - lowX);
    context->crossfeedLowB1 = lowX;
    const double highX = exp(-2.0 * DSP_PI * highCut / rate);
    context->crossfeedHighA0 = 1.0 - highGain * (1.0 - highX);
    context->crossfeedHighA1 = -highX;
    context->crossfeedHighB1 = highX;
    /* 峰值归一：低通与高提升在 DC 处相加为 1，混入对侧后整体不会变响。 */
    context->crossfeedGain = 1.0 / (1.0 - highGain + lowGain);
}

static void crossfeed_frame(NeiroDSPContext *context, double left, double right,
                            double *outLeft, double *outRight) {
    const double lowLeft = context->crossfeedLowA0 * left
        + context->crossfeedLowB1 * context->crossfeedLowState[0];
    const double lowRight = context->crossfeedLowA0 * right
        + context->crossfeedLowB1 * context->crossfeedLowState[1];
    const double highLeft = context->crossfeedHighA0 * left
        + context->crossfeedHighA1 * context->crossfeedHighInput[0]
        + context->crossfeedHighB1 * context->crossfeedHighState[0];
    const double highRight = context->crossfeedHighA0 * right
        + context->crossfeedHighA1 * context->crossfeedHighInput[1]
        + context->crossfeedHighB1 * context->crossfeedHighState[1];
    context->crossfeedLowState[0] = lowLeft;
    context->crossfeedLowState[1] = lowRight;
    context->crossfeedHighInput[0] = left;
    context->crossfeedHighInput[1] = right;
    context->crossfeedHighState[0] = highLeft;
    context->crossfeedHighState[1] = highRight;
    *outLeft = (highLeft + lowRight) * context->crossfeedGain;
    *outRight = (highRight + lowLeft) * context->crossfeedGain;
}

static void crossfeed_reset(NeiroDSPContext *context) {
    memset(context->crossfeedLowState, 0, sizeof(context->crossfeedLowState));
    memset(context->crossfeedHighState, 0, sizeof(context->crossfeedHighState));
    memset(context->crossfeedHighInput, 0, sizeof(context->crossfeedHighInput));
    context->crossfeedActive = false;
}

static void limiter_reset(NeiroDSPContext *context) {
    memset(context->limiterLeft, 0, sizeof(context->limiterLeft));
    memset(context->limiterRight, 0, sizeof(context->limiterRight));
    context->limiterIndex = 0;
    context->limiterDequeHead = 0;
    context->limiterDequeCount = 0;
    context->limiterSampleCount = 0;
    context->limiterEnvelope = 1.0;
    context->limiterActive = false;
}

static void limiter_prime(NeiroDSPContext *context, double left, double right) {
    const uint32_t window = context->limiterLookahead;
    for (uint32_t i = 0; i < window; ++i) {
        context->limiterLeft[i] = (float)left;
        context->limiterRight[i] = (float)right;
    }
    context->limiterIndex = 0;
    context->limiterDequeHead = 0;
    context->limiterDequeCount = 0;
    context->limiterSampleCount = 0;
    context->limiterEnvelope = 1.0;
    context->limiterActive = true;
}

/* 取回 `limiterLookahead` 帧之前写入的样点并写入当前帧，同时用单调递减队列维护
 * 5 ms 前瞻窗口内的峰值幅度，供 `limit_frame` 提前平滑压低包络。 */
static double push_limiter_delay(NeiroDSPContext *context, double left, double right,
                                 double *outLeft, double *outRight) {
    const double inMag = fmax(fabs(left), fabs(right));
    const uint32_t window = context->limiterLookahead;
    if (!window) {
        *outLeft = left;
        *outRight = right;
        return inMag;
    }
    *outLeft = context->limiterLeft[context->limiterIndex];
    *outRight = context->limiterRight[context->limiterIndex];
    context->limiterLeft[context->limiterIndex] = (float)left;
    context->limiterRight[context->limiterIndex] = (float)right;
    context->limiterIndex = (context->limiterIndex + 1) % window;

    const uint64_t pos = context->limiterSampleCount++;
    while (context->limiterDequeCount > 0 &&
           (pos - context->limiterPeakPos[context->limiterDequeHead]) >= window) {
        context->limiterDequeHead = (context->limiterDequeHead + 1) % DSP_LIMITER_WINDOW_MAX;
        --context->limiterDequeCount;
    }
    while (context->limiterDequeCount > 0) {
        const uint32_t back = (context->limiterDequeHead + context->limiterDequeCount - 1) % DSP_LIMITER_WINDOW_MAX;
        if (context->limiterPeakVal[back] <= inMag) {
            --context->limiterDequeCount;
        } else {
            break;
        }
    }
    if (context->limiterDequeCount < DSP_LIMITER_WINDOW_MAX) {
        const uint32_t write = (context->limiterDequeHead + context->limiterDequeCount) % DSP_LIMITER_WINDOW_MAX;
        context->limiterPeakVal[write] = inMag;
        context->limiterPeakPos[write] = pos;
        ++context->limiterDequeCount;
    }
    const double delayedMag = fmax(fabs(*outLeft), fabs(*outRight));
    const double windowMag = context->limiterDequeCount > 0
        ? context->limiterPeakVal[context->limiterDequeHead]
        : inMag;
    return fmax(windowMag, delayedMag);
}

/* 前瞻砖墙限制器的一帧：按前瞻窗口峰值平滑压低包络，并对延迟输出施加最终天花板安全保护。 */
static double limit_frame(NeiroDSPContext *context, double lookaheadMag, double *left, double *right) {
    double target = 1.0;
    if (lookaheadMag > DSP_LIMITER_CEILING) {
        target = DSP_LIMITER_CEILING / lookaheadMag;
    }
    if (target < context->limiterEnvelope) {
        context->limiterEnvelope += (1.0 - context->limiterAttack) * (target - context->limiterEnvelope);
    } else {
        context->limiterEnvelope += (1.0 - context->limiterRelease) * (target - context->limiterEnvelope);
    }
    double appliedGain = context->limiterEnvelope;
    const double delayedMag = fmax(fabs(*left), fabs(*right));
    if (delayedMag * appliedGain > DSP_LIMITER_CEILING) {
        appliedGain = DSP_LIMITER_CEILING / delayedMag;
    }
    *left *= appliedGain;
    *right *= appliedGain;
    return appliedGain;
}

static void biquad_reset(EdgeBiquad *filter) {
    filter->z1 = filter->z2 = 0;
}

static double biquad_step(EdgeBiquad *filter, double input) {
    const double value = filter->b0 * input + filter->z1;
    filter->z1 = filter->b1 * input - filter->a1 * value + filter->z2;
    filter->z2 = filter->b2 * input - filter->a2 * value;
    return value;
}

static void biquad_set(EdgeBiquad *filter, double b0, double b1, double b2,
                       double a1, double a2) {
    filter->b0 = b0;
    filter->b1 = b1;
    filter->b2 = b2;
    filter->a1 = a1;
    filter->a2 = a2;
    biquad_reset(filter);
}

/* 二阶巴特沃斯低通/高通分子系数，共用同一个分母。
 * 该分母下 `H_lp + H_hp = 1`，但每一支的通带增益是 0.5；级联两次
 * （LR4）后 `H_lp^2 + H_hp^2 = 1`，两支通带增益各为 1，因此
 * `low + high` 才逐样本等于输入。单级直接用会让整个分频段掉 6 dB。 */
static void butterworth_pair(double frequency, double rate, double *low,
                             double *high, double *denominator) {
    const double k = tan(DSP_PI * frequency / rate);
    const double k2 = k * k;
    const double norm = 1.0 + sqrt(2.0) * k + k2;
    low[0] = k2 / norm; low[1] = 2 * k2 / norm; low[2] = k2 / norm;
    high[0] = 1.0 / norm; high[1] = -2.0 / norm; high[2] = 1.0 / norm;
    denominator[1] = 2 * (k2 - 1) / norm;
    denominator[2] = (1 - sqrt(2.0) * k + k2) / norm;
}

/* 二阶带通（constant skirt gain, peak gain = Q），用于消齿音的侧链检波。 */
static void bandpass(double centre, double q, double rate, double *numerator,
                     double *denominator) {
    const double omega = 2 * DSP_PI * centre / rate;
    const double c = cos(omega);
    const double alpha = sin(omega) / (2 * q);
    const double a0 = 1 + alpha;
    numerator[0] = alpha / a0;
    numerator[1] = 0;
    numerator[2] = -alpha / a0;
    denominator[1] = -2 * c / a0;
    denominator[2] = (1 - alpha) / a0;
}

static void prepare_de_esser(NeiroDSPContext *context) {
    const double rate = context->sampleRate;
    double low[3], high[3], denominator[3];
    butterworth_pair(DSP_DEESSER_SPLIT_HZ, rate, low, high, denominator);
    double side[3], sideDenominator[3];
    bandpass(DSP_DEESSER_SIDE_HZ, DSP_DEESSER_SIDE_Q, rate, side, sideDenominator);
    DeEsserState *state = &context->deEsser;
    for (unsigned channel = 0; channel < 2; ++channel) {
        for (unsigned stage = 0; stage < 2; ++stage) {
            biquad_set(&state->low[channel][stage], low[0], low[1], low[2],
                       denominator[1], denominator[2]);
            biquad_set(&state->high[channel][stage], high[0], high[1], high[2],
                       denominator[1], denominator[2]);
        }
        biquad_set(&state->side[channel], side[0], side[1], side[2],
                   sideDenominator[1], sideDenominator[2]);
    }
    state->detectorSmooth = exp(-1.0 / (rate * DSP_DEESSER_DETECTOR_MS / 1000.0));
    state->attack = exp(-1.0 / (rate * DSP_DEESSER_ATTACK_MS / 1000.0));
    state->release = exp(-1.0 / (rate * DSP_DEESSER_RELEASE_MS / 1000.0));
    state->threshold = pow(10.0, DSP_DEESSER_THRESHOLD_DB / 20.0);
    state->detector = 0;
    state->gain = 1;
}

static void de_esser_reset(NeiroDSPContext *context) {
    DeEsserState *state = &context->deEsser;
    for (unsigned channel = 0; channel < 2; ++channel) {
        for (unsigned stage = 0; stage < 2; ++stage) {
            biquad_reset(&state->low[channel][stage]);
            biquad_reset(&state->high[channel][stage]);
        }
        biquad_reset(&state->side[channel]);
    }
    state->detector = 0;
    state->gain = 1;
    context->deEsserActive = false;
}

/* 消齿音的一帧。低频段原样通过，高频段按 6.5 kHz 侧链能量动态压下去。
 * 用双声道检波能量的较大者：让两耳听到同样的齿音衰减，避免声像被推来推去。 */
static void de_ess_frame(NeiroDSPContext *context, double *left, double *right) {
    DeEsserState *state = &context->deEsser;
    const double lowLeft = biquad_step(&state->low[0][0], *left);
    const double lowRight = biquad_step(&state->low[1][0], *right);
    const double stageLowLeft = biquad_step(&state->low[0][1], lowLeft);
    const double stageLowRight = biquad_step(&state->low[1][1], lowRight);
    const double highLeft = biquad_step(&state->high[0][0], *left);
    const double highRight = biquad_step(&state->high[1][0], *right);
    const double stageHighLeft = biquad_step(&state->high[0][1], highLeft);
    const double stageHighRight = biquad_step(&state->high[1][1], highRight);

    const double sideLeft = biquad_step(&state->side[0], *left);
    const double sideRight = biquad_step(&state->side[1], *right);
    const double power = fmax(sideLeft * sideLeft, sideRight * sideRight);
    state->detector += (1 - state->detectorSmooth) * (power - state->detector);
    const double detected = sqrt(fmax(state->detector, 0));
    double target = 1;
    if (detected > state->threshold) {
        const double over = 20 * log10(detected / state->threshold);
        target = pow(10.0, -fmin(over, DSP_DEESSER_MAX_REDUCTION_DB) / 20.0);
    }
    const double alpha = target < state->gain ? state->attack : state->release;
    state->gain += (1 - alpha) * (target - state->gain);
    *left = stageLowLeft + stageHighLeft * state->gain;
    *right = stageLowRight + stageHighRight * state->gain;
}

static void prepare_expander(NeiroDSPContext *context) {
    const double rate = context->sampleRate;
    /* 检波用 1 kHz 二阶低通近似 RMS 包络即可：门限在 -54 dBFS 附近，
     * 只关心能量缓慢变化，不需要宽带精确 RMS。 */
    double numerator[3], denominator[3];
    const double omega = 2 * DSP_PI * 1000.0 / rate;
    const double c = cos(omega);
    const double alpha = sin(omega) / sqrt(2.0);
    const double a0 = 1 + alpha;
    numerator[0] = (1 - c) / 2 / a0;
    numerator[1] = (1 - c) / a0;
    numerator[2] = (1 - c) / 2 / a0;
    denominator[1] = -2 * c / a0;
    denominator[2] = (1 - alpha) / a0;
    ExpanderState *state = &context->expander;
    for (unsigned channel = 0; channel < 2; ++channel) {
        biquad_set(&state->detector[channel], numerator[0], numerator[1], numerator[2],
                   denominator[1], denominator[2]);
    }
    state->smooth = exp(-1.0 / (rate * DSP_EXPANDER_DETECTOR_MS / 1000.0));
    state->attack = exp(-1.0 / (rate * DSP_EXPANDER_ATTACK_MS / 1000.0));
    state->release = exp(-1.0 / (rate * DSP_EXPANDER_RELEASE_MS / 1000.0));
    state->envelope = 0;
    state->gain = 1;
    state->open = false;
}

static void expander_reset(NeiroDSPContext *context) {
    ExpanderState *state = &context->expander;
    for (unsigned channel = 0; channel < 2; ++channel) biquad_reset(&state->detector[channel]);
    state->envelope = 0;
    state->gain = 1;
    state->open = false;
    context->expanderActive = false;
}

/* 底噪扩展门的一帧：6 dB 迟滞决定开/关，关闭时低于开门阈值向下扩展（上限 30 dB）；
 * 开门用 5 ms 快攻避免吞掉轻声起音，关门用 150 ms 缓释让尾音自然衰减。 */
static void expand_frame(NeiroDSPContext *context, double *left, double *right) {
    ExpanderState *state = &context->expander;
    const double detectedLeft = biquad_step(&state->detector[0], *left);
    const double detectedRight = biquad_step(&state->detector[1], *right);
    const double power = (detectedLeft * detectedLeft + detectedRight * detectedRight) * 0.5;
    state->envelope += (1 - state->smooth) * (power - state->envelope);
    const double levelDB = 10 * log10(fmax(state->envelope, 1e-30));
    const double openThreshold = DSP_EXPANDER_THRESHOLD_DB + DSP_EXPANDER_HYSTERESIS_DB / 2;
    const double closeThreshold = DSP_EXPANDER_THRESHOLD_DB - DSP_EXPANDER_HYSTERESIS_DB / 2;
    if (state->open) {
        if (levelDB < closeThreshold) state->open = false;
    } else if (levelDB > openThreshold) {
        state->open = true;
    }
    double target = 1.0;
    if (!state->open) {
        const double below = fmax(0.0, openThreshold - levelDB);
        const double attenuation = fmin(below * (DSP_EXPANDER_RATIO - 1.0),
                                        DSP_EXPANDER_MAX_ATTENUATION_DB);
        target = pow(10.0, -attenuation / 20.0);
    }
    const double alpha = target > state->gain ? state->attack : state->release;
    state->gain += (1 - alpha) * (target - state->gain);
    *left *= state->gain;
    *right *= state->gain;
}

static void prepare_effects(NeiroDSPContext *context) {
    const double rate = context->sampleRate;
    const double highHz[3] = {120, 0, 400};
    const double lowHz[3] = {7000, 900, 2800};
    const double tapsMs[4] = {17, 31, 47, 73};
    for (unsigned scene = 0; scene < 3; ++scene) {
        context->sceneHighAlpha[scene] = (float)exp(-2 * DSP_PI * highHz[scene] / rate);
        context->sceneLowAlpha[scene] = (float)(1 - exp(-2 * DSP_PI * fmin(lowHz[scene], 0.4 * rate) / rate));
    }
    for (unsigned tap = 0; tap < 4; ++tap) context->sceneTapFrames[tap] = frames_for_ms(rate, tapsMs[tap]);
    context->rmsFastAlpha = exp(-1 / (rate * 0.05));
    context->rmsSlowAlpha = exp(-1 / (rate * 0.3));
    context->gainAttack[0] = exp(-1 / (rate * 0.03));
    context->gainRelease[0] = exp(-1 / (rate * 0.2));
    context->gainAttack[1] = exp(-1 / (rate * 0.15));
    context->gainRelease[1] = exp(-1 / (rate * 1.0));
    /* 限制器延迟线帧数按采样率缩放，但不超过分配上限（192 kHz 的 5 ms）。 */
    uint32_t lookahead = frames_for_ms(rate, DSP_LIMITER_LOOKAHEAD_MS);
    if (lookahead > DSP_LIMITER_WINDOW_MAX) lookahead = DSP_LIMITER_WINDOW_MAX;
    context->limiterLookahead = lookahead;
    context->limiterAttack = exp(-1 / (rate * DSP_LIMITER_ATTACK_MS / 1000.0));
    context->limiterRelease = exp(-1 / (rate * DSP_LIMITER_RELEASE_MS / 1000.0));
    prepare_crossfeed(context);
    prepare_de_esser(context);
    prepare_expander(context);
    reset_effect_history(context);
}

static void reset_processing(NeiroDSPContext *context) {
    const ParameterSnapshot *snapshot = &context->slots[context->readIndex];
    const float flat[NEIRO_DSP_EQ_BANDS] = {0};
    uint32_t unsupported = 0;
    NeiroDSPComputeEQ(snapshot->settings.eqEnabled ? snapshot->settings.eqDB : flat,
                      context->sampleRate, context->targetCoefficients, &unsupported);
    if (snapshot->settings.lowCutEnabled) {
        compute_low_cut(context->sampleRate, context->targetCoefficients + NEIRO_DSP_SECTION_LOW_CUT * 5);
    }
    memcpy(context->activeCoefficients, context->targetCoefficients, sizeof(context->targetCoefficients));
    configure_bank(&context->banks[0], context->targetCoefficients);
    configure_bank(&context->banks[1], context->targetCoefficients);
    context->activeBank = 0;
    context->eqFadeRemaining = 0;
    context->eqCooldown = 0;
    memcpy(context->matrix, snapshot->matrix, sizeof(context->matrix));
    memcpy(context->targetMatrix, snapshot->matrix, sizeof(context->matrix));
    context->wet = context->targetWet = snapshot->settings.enabled ? 1 : 0;
    context->rampRemaining = 0;
    memcpy(context->effects, snapshot->effects, sizeof(context->effects));
    if (context->effects[FX_DEESSER_WET] != 0 && !(context->sampleRate > DSP_DEESSER_SIDE_HZ * 2.6)) {
        context->effects[FX_DEESSER_WET] = 0;
    }
    memcpy(context->targetEffects, context->effects, sizeof(context->effects));
    context->effectRampRemaining = 0;
    context->volumeMode = snapshot->settings.volumeThresholdMode;
    context->effectsBypassed = context->wet == 0;
    reset_effect_history(context);
    const bool active = context->wet > 0;
    context->crossfeedActive = active && context->effects[FX_CROSSFEED_WET] > 0;
    context->deEsserActive = active && context->effects[FX_DEESSER_WET] > 0;
    context->expanderActive = active && context->effects[FX_EXPANDER_WET] > 0;
    context->limiterActive = active && context->effects[FX_LIMITER_WET] > 0;
    clear_history(context);
    atomic_store_explicit(&context->unsupportedEQMask, unsupported, memory_order_relaxed);
    atomic_store_explicit(&context->appliedRevision, snapshot->settings.revision, memory_order_relaxed);
    atomic_store_explicit(&context->needsCoefficientRefresh, false, memory_order_relaxed);
}

bool NeiroDSPPrepare(NeiroDSPContext *context, double sampleRate) {
    if (!context) return false;
    context->prepared = false;
    /* 新资源/新格式重新准备：上一份资源的瞬时取源错误不再对当前资源生效。 */
    atomic_store_explicit(&context->sourceError, 0, memory_order_relaxed);
    if (!valid_rate(sampleRate)) {
        atomic_store_explicit(&context->formatStatus, NeiroDSPFormatUnsupported, memory_order_release);
        return false;
    }
    context->sampleRate = sampleRate;
    context->historyLength = frames_for_ms(sampleRate, 50);
    context->eqFadeLength = frames_for_ms(sampleRate, 20);
    prepare_effects(context);
    atomic_store_explicit(&context->sampleRateBits, double_bits(sampleRate), memory_order_release);
    consume_parameters(context);
    reset_processing(context);
    context->prepared = true;
    atomic_store_explicit(&context->formatStatus, NeiroDSPFormatSupported, memory_order_release);
    return true;
}

void NeiroDSPUnprepare(NeiroDSPContext *context) {
    if (!context) return;
    context->prepared = false;
    atomic_store_explicit(&context->formatStatus, NeiroDSPFormatUnknown, memory_order_release);
}

static void accept_parameters(NeiroDSPContext *context) {
    const ParameterSnapshot *snapshot = &context->slots[context->readIndex];
    const float wet = snapshot->settings.enabled ? 1 : 0;
    float requested[FX_COUNT];
    memcpy(requested, snapshot->effects, sizeof(requested));
    /* 消齿音的侧链中心是 6.5 kHz，需要 2.6 倍采样率余量才稳定。8 kHz 这类低采样率
     * 音源上强制不启用——否则带通在接近半奈奎斯特处系数发散，会直接啸叫。
     * 快照里的原始意图不动，采样率足够时下一次 accept 自动恢复，不必让用户重开。 */
    if (requested[FX_DEESSER_WET] != 0 && !(context->sampleRate > DSP_DEESSER_SIDE_HZ * 2.6)) {
        requested[FX_DEESSER_WET] = 0;
    }
    if (memcmp(context->targetEffects, requested, sizeof(context->effects))) {
        memcpy(context->startEffects, context->effects, sizeof(context->effects));
        memcpy(context->targetEffects, requested, sizeof(context->effects));
        context->effectRampRemaining = context->effectRampLength = frames_for_ms(context->sampleRate, 20);
    }
    context->volumeMode = snapshot->settings.volumeThresholdMode;
    if (memcmp(context->targetMatrix, snapshot->matrix, sizeof(context->matrix)) || context->targetWet != wet) {
        context->rampRemaining = frames_for_ms(context->sampleRate, 10);
        context->rampLength = context->rampRemaining;
        context->targetWet = wet;
        context->rampStartWet = context->wet;
        for (unsigned i = 0; i < 4; ++i) {
            context->targetMatrix[i] = snapshot->matrix[i];
            context->rampStartMatrix[i] = context->matrix[i];
        }
    }
    if (snapshot->coefficientRate == context->sampleRate) {
        memcpy(context->targetCoefficients, snapshot->coefficients, sizeof(context->targetCoefficients));
        atomic_store_explicit(&context->unsupportedEQMask, snapshot->unsupportedMask, memory_order_relaxed);
        atomic_store_explicit(&context->needsCoefficientRefresh, false, memory_order_relaxed);
    } else {
        /* prepare raced a publisher. Control sees this flag and republishes at the new rate. */
        atomic_store_explicit(&context->needsCoefficientRefresh, true, memory_order_release);
    }
    atomic_store_explicit(&context->appliedRevision, snapshot->settings.revision, memory_order_relaxed);
}

static void warm_bank(NeiroDSPContext *context, unsigned bankIndex) {
    uint32_t remaining = context->historyCount;
    uint32_t cursor = (context->historyIndex + context->historyLength - remaining) % context->historyLength;
    while (remaining) {
        uint32_t count = remaining < DSP_CHUNK ? remaining : DSP_CHUNK;
        if (count > context->historyLength - cursor) count = context->historyLength - cursor;
        filter_bank(&context->banks[bankIndex], context->history[0] + cursor, context->history[1] + cursor,
                     context->alternate[0], context->alternate[1], count);
        cursor = (cursor + count) % context->historyLength;
        remaining -= count;
    }
}

static void start_eq_transition(NeiroDSPContext *context) {
    if (context->eqFadeRemaining || context->eqCooldown ||
        !memcmp(context->activeCoefficients, context->targetCoefficients, sizeof(context->targetCoefficients))) return;
    const unsigned next = 1u - context->activeBank;
    configure_bank(&context->banks[next], context->targetCoefficients);
    warm_bank(context, next);
    memcpy(context->transitionCoefficients, context->targetCoefficients, sizeof(context->transitionCoefficients));
    context->eqFadeRemaining = context->eqFadeLength;
    context->eqCooldown = frames_for_ms(context->sampleRate, 40);
}

static void advance_matrix(NeiroDSPContext *context) {
    if (!context->rampRemaining) return;
    if (--context->rampRemaining == 0) {
        memcpy(context->matrix, context->targetMatrix, sizeof(context->matrix));
        context->wet = context->targetWet;
        return;
    }
    const float progress = (float)(context->rampLength - context->rampRemaining) / context->rampLength;
    for (unsigned i = 0; i < 4; ++i) {
        context->matrix[i] = context->rampStartMatrix[i] +
                              progress * (context->targetMatrix[i] - context->rampStartMatrix[i]);
    }
    context->wet = context->rampStartWet + progress * (context->targetWet - context->rampStartWet);
}

static void advance_effects(NeiroDSPContext *context) {
    if (!context->effectRampRemaining) return;
    if (--context->effectRampRemaining == 0) {
        memcpy(context->effects, context->targetEffects, sizeof(context->effects));
        return;
    }
    const float progress = (float)(context->effectRampLength - context->effectRampRemaining) / context->effectRampLength;
    for (unsigned i = 0; i < FX_COUNT; ++i) {
        context->effects[i] = context->startEffects[i] + progress * (context->targetEffects[i] - context->startEffects[i]);
    }
}

static float scene_filter(NeiroDSPContext *context, unsigned scene, unsigned channel, float input) {
    SceneFilterState *state = &context->sceneFilters[scene];
    const unsigned stages = scene == 0 ? 1 : 2;
    for (unsigned stage = 0; stage < stages; ++stage) {
        if (scene != 1) {
            const double highValue = context->sceneHighAlpha[scene] *
                ((double)state->highOutput[channel][stage] + input - state->highInput[channel][stage]);
            float high = (float)fmax(-FLT_MAX, fmin(FLT_MAX, highValue));
            if (fabsf(high) < 1e-20f) high = 0;
            state->highInput[channel][stage] = input;
            state->highOutput[channel][stage] = high;
            input = high;
        }
        float *low = &state->lowOutput[channel][stage];
        *low = (float)((double)*low + context->sceneLowAlpha[scene] * ((double)input - *low));
        if (fabsf(*low) < 1e-20f) *low = 0;
        input = *low;
    }
    return input;
}

static float scene_delayed(const NeiroDSPContext *context, unsigned channel, uint32_t frames) {
    if (context->sceneDelayCount < frames) return 0;
    const uint32_t index = (context->sceneDelayIndex + DSP_SCENE_DELAY - frames) % DSP_SCENE_DELAY;
    return context->sceneDelay[channel][index];
}

static void process_scene(NeiroDSPContext *context, unsigned scene, float left, float right,
                          float *outLeft, float *outRight) {
    context->sceneActive[scene] = true;
    if (scene == 1) {
        const float mid = left * 0.5f + right * 0.5f;
        const float side = (left * 0.5f - right * 0.5f) * 0.25f;
        *outLeft = scene_filter(context, scene, 0, mid + side);
        *outRight = scene_filter(context, scene, 1, mid - side);
    } else if (scene == 2) {
        const float mono = left * 0.5f + right * 0.5f;
        const float filtered = scene_filter(context, scene, 0, mono);
        *outLeft = *outRight = tanhf(filtered * 1.7f) / 1.7f;
    } else {
        static const float tapGains[4] = {0.24f, 0.18f, 0.12f, 0.08f};
        float echoLeft = 0, echoRight = 0;
        for (unsigned tap = 0; tap < 4; ++tap) {
            const float dl = scene_delayed(context, 0, context->sceneTapFrames[tap]);
            const float dr = scene_delayed(context, 1, context->sceneTapFrames[tap]);
            echoLeft += (0.85f * dl + 0.15f * dr) * tapGains[tap];
            echoRight += (0.85f * dr + 0.15f * dl) * tapGains[tap];
        }
        const float feedbackLeft = scene_delayed(context, 0, context->sceneTapFrames[3]);
        const float feedbackRight = scene_delayed(context, 1, context->sceneTapFrames[3]);
        const float writeLeft = scene_filter(context, scene, 0, left) + 0.28f * feedbackLeft;
        const float writeRight = scene_filter(context, scene, 1, right) + 0.28f * feedbackRight;
        context->sceneDelay[0][context->sceneDelayIndex] = fmaxf(-1.2f, fminf(1.2f, writeLeft));
        context->sceneDelay[1][context->sceneDelayIndex] = fmaxf(-1.2f, fminf(1.2f, writeRight));
        context->sceneDelayIndex = (context->sceneDelayIndex + 1) % DSP_SCENE_DELAY;
        if (context->sceneDelayCount < DSP_SCENE_DELAY) ++context->sceneDelayCount;
        *outLeft = 0.78f * left + echoLeft;
        *outRight = 0.78f * right + echoRight;
    }
}

static void process_scene_and_width(NeiroDSPContext *context, float *left, float *right) {
    const float dryLeft = *left, dryRight = *right;
    float wetSumLeft = 0, wetSumRight = 0, totalMix = 0;
    for (unsigned scene = 0; scene < 3; ++scene) {
        const float mix = context->effects[FX_BATHROOM + scene];
        if (mix > 0) {
            float wetLeft, wetRight;
            process_scene(context, scene, dryLeft, dryRight, &wetLeft, &wetRight);
            wetSumLeft += mix * wetLeft;
            wetSumRight += mix * wetRight;
            totalMix += mix;
        } else if (context->sceneActive[scene]) {
            clear_scene(context, scene);
        }
    }
    if (totalMix > 0) {
        /* A fully wet mono scene must not retain channel-dependent subtraction rounding. */
        *left = (1 - totalMix) * dryLeft + wetSumLeft;
        *right = (1 - totalMix) * dryRight + wetSumRight;
    }
    const float width = context->effects[FX_WIDTH];
    if (width != 1) {
        const float mid = *left * 0.5f + *right * 0.5f;
        const float side = (*left * 0.5f - *right * 0.5f) * width;
        *left = mid + side;
        *right = mid - side;
    }
}

static void process_orbit(NeiroDSPContext *context, float *left, float *right) {
    const float depth = context->effects[FX_ORBIT_DEPTH];
    if (depth > 0) {
        const float pan = (float)sin(context->orbitPhase) * depth;
        *left *= 1 - fmaxf(0, pan);
        *right *= 1 + fminf(0, pan);
        context->orbitPhase += context->effects[FX_ORBIT_SPEED] * (DSP_PI / 180) / context->sampleRate;
        if (context->orbitPhase >= 2 * DSP_PI) context->orbitPhase -= 2 * DSP_PI;
    } else {
        context->orbitPhase = 0;
    }
}

static void process_volume(NeiroDSPContext *context, float *left, float *right) {
    const float wet = context->effects[FX_VOLUME_WET];
    if (wet == 0) {
        context->rmsFastPower = context->rmsSlowPower = 0;
        context->automaticGain = 1;
        context->noiseGateOpen = false;
        return;
    }
    /* A time-based estimator gives identical results regardless of callback block size. */
    const double power = ((double)*left * *left + (double)*right * *right) * 0.5;
    context->rmsFastPower += (1 - context->rmsFastAlpha) * (power - context->rmsFastPower);
    context->rmsSlowPower += (1 - context->rmsSlowAlpha) * (power - context->rmsSlowPower);
    if (context->rmsFastPower < 1e-24) context->rmsFastPower = 0;
    if (context->rmsSlowPower < 1e-24) context->rmsSlowPower = 0;
    if (context->rmsFastPower >= 1e-7) context->noiseGateOpen = true; /* -70 dBFS */
    if (context->rmsFastPower <= 3.162277660168379e-8) context->noiseGateOpen = false; /* -75 dBFS */
    const int mode = context->volumeMode;
    const double rms = sqrt(mode ? context->rmsSlowPower : context->rmsFastPower);
    double desired = 1;
    if (rms > 1e-12) {
        if (mode) desired = context->effects[FX_TARGET] / rms;
        else if (rms > context->effects[FX_UPPER]) desired = context->effects[FX_UPPER] / rms;
        else if (rms < context->effects[FX_LOWER]) desired = context->effects[FX_LOWER] / rms;
    }
    /* Only enhancement is capped; attenuation must be able to reach every valid target. */
    desired = fmin(context->effects[FX_MAX_BOOST], desired);
    if (!context->noiseGateOpen && desired > 1) desired = 1;
    const double alpha = desired < context->automaticGain ? context->gainAttack[mode] : context->gainRelease[mode];
    context->automaticGain += (1 - alpha) * (desired - context->automaticGain);
    const double gain = (1 - wet) + wet * context->automaticGain;
    *left = (float)fmax(-FLT_MAX, fmin(FLT_MAX, *left * gain));
    *right = (float)fmax(-FLT_MAX, fmin(FLT_MAX, *right * gain));
}

static void store_capture(NeiroDSPContext *context, const float *left, const float *right, uint32_t frames) {
    uint32_t position = atomic_load_explicit(&context->capturedFrames, memory_order_relaxed);
    uint32_t count = context->captureCapacity - position;
    if (count > frames) count = frames;
    if (!count) return;
    memcpy(context->captureLeft + position, left, count * sizeof(float));
    memcpy(context->captureRight + position, right, count * sizeof(float));
    atomic_store_explicit(&context->capturedFrames, position + count, memory_order_release);
}

bool NeiroDSPProcessPlanar(NeiroDSPContext *context, float *left, float *right,
                           uint32_t frames, uint32_t leftCapacity, uint32_t rightCapacity,
                           bool discontinuity) {
    if (!context || !context->prepared) return false;
    const uintptr_t leftAddress = (uintptr_t)left;
    const uintptr_t rightAddress = (uintptr_t)right;
    const uintptr_t separation = leftAddress > rightAddress ? leftAddress - rightAddress : rightAddress - leftAddress;
    if (frames > leftCapacity || frames > rightCapacity ||
        (frames && (!left || !right || leftAddress % _Alignof(float) || rightAddress % _Alignof(float) ||
                    (uint64_t)separation < (uint64_t)frames * sizeof(float)))) {
        atomic_fetch_add_explicit(&context->invalidBufferCount, 1, memory_order_relaxed);
        return false;
    }
    const bool changed = consume_parameters(context);
    if (changed) accept_parameters(context);
    if (discontinuity) {
        /* No coefficient calculation on process: prepare/current targets are already ready. */
        configure_bank(&context->banks[0], context->targetCoefficients);
        configure_bank(&context->banks[1], context->targetCoefficients);
        memcpy(context->activeCoefficients, context->targetCoefficients, sizeof(context->activeCoefficients));
        context->activeBank = 0;
        context->eqFadeRemaining = context->eqCooldown = 0;
        memcpy(context->matrix, context->targetMatrix, sizeof(context->matrix));
        context->wet = context->targetWet;
        context->rampRemaining = 0;
        memcpy(context->effects, context->targetEffects, sizeof(context->effects));
        context->effectRampRemaining = 0;
        reset_effect_history(context);
        context->effectsBypassed = context->wet == 0;
        const bool active = context->wet > 0;
        context->crossfeedActive = active && context->effects[FX_CROSSFEED_WET] > 0;
        context->deEsserActive = active && context->effects[FX_DEESSER_WET] > 0;
        context->expanderActive = active && context->effects[FX_EXPANDER_WET] > 0;
        context->limiterActive = active && context->effects[FX_LIMITER_WET] > 0;
        clear_history(context);
    }
    uint32_t badFrames = 0, limited = 0;
    float peak = 0;
    for (uint32_t offset = 0; offset < frames;) {
        start_eq_transition(context);
        uint32_t count = frames - offset;
        if (count > DSP_CHUNK) count = DSP_CHUNK;
        if (context->eqFadeRemaining && count > context->eqFadeRemaining) count = context->eqFadeRemaining;
        if (context->eqCooldown && count > context->eqCooldown) count = context->eqCooldown;
        for (uint32_t i = 0; i < count; ++i) {
            const float l = left[offset + i], r = right[offset + i];
            const bool invalid = !isfinite(l) || !isfinite(r);
            context->invalid[i] = invalid;
            context->input[0][i] = invalid ? 0 : l;
            context->input[1][i] = invalid ? 0 : r;
        }
        filter_bank(&context->banks[context->activeBank], context->input[0], context->input[1],
                     context->filtered[0], context->filtered[1], count);
        if (context->eqFadeRemaining) {
            filter_bank(&context->banks[1u - context->activeBank], context->input[0], context->input[1],
                         context->alternate[0], context->alternate[1], count);
        }
        bool resetNeeded = false;
        for (uint32_t i = 0; i < count; ++i) {
            float l = context->filtered[0][i], r = context->filtered[1][i];
            if (context->eqFadeRemaining) {
                const float blend = (float)(context->eqFadeLength - context->eqFadeRemaining + i + 1) / context->eqFadeLength;
                l = (1 - blend) * l + blend * context->alternate[0][i];
                r = (1 - blend) * r + blend * context->alternate[1][i];
            }
            advance_matrix(context);
            advance_effects(context);
            if (context->wet > 0) {
                context->effectsBypassed = false;
                process_scene_and_width(context, &l, &r);
            } else if (!context->effectsBypassed) {
                reset_effect_history(context);
                context->effectsBypassed = true;
            }
            float outLeft = context->matrix[0] * l + context->matrix[1] * r;
            float outRight = context->matrix[2] * l + context->matrix[3] * r;
            bool invalid = context->invalid[i] || !isfinite(outLeft) || !isfinite(outRight);
            if (!isfinite(l) || !isfinite(r)) resetNeeded = true;
            if (context->wet == 0) {
                /* The disabled endpoint is bit-exact for finite input, including signed zero. */
                outLeft = context->input[0][i];
                outRight = context->input[1][i];
                invalid = context->invalid[i];
            } else if (!invalid) {
                /* Pan after channel selection so mono-mixed or duplicated stereo output can move left/right. */
                process_orbit(context, &outLeft, &outRight);
                const float crossfeedWet = context->effects[FX_CROSSFEED_WET];
                if (crossfeedWet > 0) {
                    context->crossfeedActive = true;
                    const double dryLeft = outLeft, dryRight = outRight;
                    double feedLeft = 0, feedRight = 0;
                    crossfeed_frame(context, dryLeft, dryRight, &feedLeft, &feedRight);
                    if (crossfeedWet < 1.0f) {
                        outLeft = (float)(dryLeft * (1.0 - crossfeedWet) + feedLeft * crossfeedWet);
                        outRight = (float)(dryRight * (1.0 - crossfeedWet) + feedRight * crossfeedWet);
                    } else {
                        outLeft = (float)feedLeft;
                        outRight = (float)feedRight;
                    }
                } else if (context->crossfeedActive) {
                    crossfeed_reset(context);
                }
                process_volume(context, &outLeft, &outRight);
                /* 消齿音在限制器之前：先压掉齿音峰值，避免齿音触发限制器把整段压低。 */
                const float deEsserWet = context->effects[FX_DEESSER_WET];
                if (deEsserWet > 0) {
                    context->deEsserActive = true;
                    const double dryLeft = outLeft, dryRight = outRight;
                    double filteredLeft = dryLeft, filteredRight = dryRight;
                    de_ess_frame(context, &filteredLeft, &filteredRight);
                    if (deEsserWet < 1.0f) {
                        outLeft = (float)(dryLeft * (1.0 - deEsserWet) + filteredLeft * deEsserWet);
                        outRight = (float)(dryRight * (1.0 - deEsserWet) + filteredRight * deEsserWet);
                    } else {
                        outLeft = (float)filteredLeft;
                        outRight = (float)filteredRight;
                    }
                } else if (context->deEsserActive) {
                    de_esser_reset(context);
                }
                /* 扩展门放在最后一级：只对混音后残留的底噪动手，避免被后续增益重新放大。 */
                const float expanderWet = context->effects[FX_EXPANDER_WET];
                if (expanderWet > 0) {
                    context->expanderActive = true;
                    const double dryLeft = outLeft, dryRight = outRight;
                    double gatedLeft = dryLeft, gatedRight = dryRight;
                    expand_frame(context, &gatedLeft, &gatedRight);
                    if (expanderWet < 1.0f) {
                        outLeft = (float)(dryLeft * (1.0 - expanderWet) + gatedLeft * expanderWet);
                        outRight = (float)(dryRight * (1.0 - expanderWet) + gatedRight * expanderWet);
                    } else {
                        outLeft = (float)gatedLeft;
                        outRight = (float)gatedRight;
                    }
                } else if (context->expanderActive) {
                    expander_reset(context);
                }
                /* 前瞻限制器在干湿混合前生效，防止延迟湿信号与干信号相位叠加产生梳状滤波。 */
                const float limiterWet = context->effects[FX_LIMITER_WET];
                if (limiterWet > 0) {
                    const double dryLeft = outLeft, dryRight = outRight;
                    if (!context->limiterActive) {
                        limiter_prime(context, dryLeft, dryRight);
                    }
                    double delayedLeft = dryLeft, delayedRight = dryRight;
                    const double lookaheadMag = push_limiter_delay(context, dryLeft, dryRight,
                                                                   &delayedLeft, &delayedRight);
                    const double appliedGain = limit_frame(context, lookaheadMag,
                                                           &delayedLeft, &delayedRight);
                    if (appliedGain < 0.999999) ++limited;
                    if (limiterWet < 1.0f) {
                        outLeft = (float)(dryLeft * (1.0 - limiterWet) + delayedLeft * limiterWet);
                        outRight = (float)(dryRight * (1.0 - limiterWet) + delayedRight * limiterWet);
                    } else {
                        outLeft = (float)delayedLeft;
                        outRight = (float)delayedRight;
                    }
                } else if (context->limiterActive) {
                    limiter_reset(context);
                }
                /* 硬钳位只防数值边角；限制器自己的天花板是 -0.3 dBFS。 */
                outLeft = fmaxf(-1, fminf(1, outLeft));
                outRight = fmaxf(-1, fminf(1, outRight));
                outLeft = context->wet * outLeft + (1 - context->wet) * context->input[0][i];
                outRight = context->wet * outRight + (1 - context->wet) * context->input[1][i];
                invalid = !isfinite(outLeft) || !isfinite(outRight);
            }
            if (invalid) {
                outLeft = outRight = 0;
                reset_effect_history(context);
                ++badFrames;
            }
            left[offset + i] = outLeft;
            right[offset + i] = outRight;
            peak = fmaxf(peak, fmaxf(fabsf(outLeft), fabsf(outRight)));
            context->history[0][context->historyIndex] = context->input[0][i];
            context->history[1][context->historyIndex] = context->input[1][i];
            context->historyIndex = (context->historyIndex + 1) % context->historyLength;
            if (context->historyCount < context->historyLength) ++context->historyCount;
        }
        if (context->eqFadeRemaining) {
            context->eqFadeRemaining -= count;
            if (!context->eqFadeRemaining) {
                context->activeBank = 1u - context->activeBank;
                memcpy(context->activeCoefficients, context->transitionCoefficients, sizeof(context->activeCoefficients));
            }
        }
        if (context->eqCooldown) context->eqCooldown -= count;
        if (resetNeeded) {
            reset_bank(&context->banks[0]);
            reset_bank(&context->banks[1]);
            clear_history(context);
        }
        store_capture(context, left + offset, right + offset, count);
        offset += count;
    }
    atomic_fetch_add_explicit(&context->processCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&context->processedFrames, frames, memory_order_relaxed);
    atomic_fetch_add_explicit(&context->invalidSampleCount, badFrames, memory_order_relaxed);
    atomic_fetch_add_explicit(&context->limitedFrames, limited, memory_order_relaxed);
    atomic_store_explicit(&context->outputPeakBits, float_bits(peak), memory_order_relaxed);
    return true;
}

NeiroDSPDiagnostics NeiroDSPReadDiagnostics(const NeiroDSPContext *context) {
    NeiroDSPDiagnostics result = {0};
    if (!context) return result;
    /* Independent counters are approximate telemetry, never a coherent parameter snapshot. */
    result.processCount = atomic_load_explicit(&context->processCount, memory_order_relaxed);
    result.processedFrames = atomic_load_explicit(&context->processedFrames, memory_order_relaxed);
    result.limitedFrames = atomic_load_explicit(&context->limitedFrames, memory_order_relaxed);
    result.appliedRevision = atomic_load_explicit(&context->appliedRevision, memory_order_relaxed);
    result.formatStatus = atomic_load_explicit(&context->formatStatus, memory_order_acquire);
    result.sourceError = atomic_load_explicit(&context->sourceError, memory_order_relaxed);
    result.invalidSampleCount = atomic_load_explicit(&context->invalidSampleCount, memory_order_relaxed);
    result.invalidBufferCount = atomic_load_explicit(&context->invalidBufferCount, memory_order_relaxed);
    result.unsupportedEQMask = atomic_load_explicit(&context->unsupportedEQMask, memory_order_relaxed);
    result.capturedFrames = atomic_load_explicit(&context->capturedFrames, memory_order_acquire);
    result.sampleRate = bits_double(atomic_load_explicit(&context->sampleRateBits, memory_order_acquire));
    result.outputPeak = bits_float(atomic_load_explicit(&context->outputPeakBits, memory_order_relaxed));
    result.needsCoefficientRefresh = atomic_load_explicit(&context->needsCoefficientRefresh, memory_order_acquire);
    result.finalized = atomic_load_explicit(&context->finalized, memory_order_acquire);
    return result;
}

uint32_t NeiroDSPCopyCapture(const NeiroDSPContext *context, float *left, float *right, uint32_t capacity) {
    if (!context || !left || !right) return 0;
    uint32_t count = atomic_load_explicit(&context->capturedFrames, memory_order_acquire);
    if (count > capacity) count = capacity;
    if (count) {
        memcpy(left, context->captureLeft, count * sizeof(float));
        memcpy(right, context->captureRight, count * sizeof(float));
    }
    return count;
}

void NeiroDSPFinalize(NeiroDSPContext *context) {
    if (context) atomic_store_explicit(&context->finalized, true, memory_order_release);
}

bool NeiroDSPIsFinalized(const NeiroDSPContext *context) {
    return context && atomic_load_explicit(&context->finalized, memory_order_acquire);
}

void NeiroDSPDestroy(NeiroDSPContext *context) {
    if (!context) return;
#ifdef __APPLE__
    for (unsigned i = 0; i < 2; ++i) {
        if (context->banks[i].setup) vDSP_biquadm_DestroySetup(context->banks[i].setup);
    }
#endif
    free(context->captureLeft);
    free(context->captureRight);
    free(context);
}

#ifdef __APPLE__
bool NeiroDSPIsSupportedFormat(const AudioStreamBasicDescription *format) {
    if (!format || !valid_rate(format->mSampleRate) || format->mFormatID != kAudioFormatLinearPCM ||
        format->mChannelsPerFrame != 2 || format->mBitsPerChannel != 32 || format->mBytesPerFrame != 4 ||
        format->mFramesPerPacket < 1 || format->mFramesPerPacket > UINT32_MAX / 4 ||
        format->mBytesPerPacket != format->mFramesPerPacket * 4) return false;
    const AudioFormatFlags required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved;
    const AudioFormatFlags forbidden = kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsAlignedHigh |
                                        kAudioFormatFlagIsSignedInteger;
    return (format->mFormatFlags & required) == required && !(format->mFormatFlags & forbidden);
}

static void tap_init(MTAudioProcessingTapRef tap, void *clientInfo, void **storageOut) {
    (void)tap;
    *storageOut = clientInfo;
}

static void tap_finalize(MTAudioProcessingTapRef tap) {
    NeiroDSPFinalize(MTAudioProcessingTapGetStorage(tap));
}

static void tap_prepare(MTAudioProcessingTapRef tap, CMItemCount maximumFrames,
                         const AudioStreamBasicDescription *format) {
    (void)maximumFrames; /* Fixed scratch processes arbitrarily-sized valid buffers in chunks. */
    NeiroDSPContext *context = MTAudioProcessingTapGetStorage(tap);
    if (NeiroDSPIsSupportedFormat(format)) {
        NeiroDSPPrepare(context, format->mSampleRate);
    } else {
        context->prepared = false;
        atomic_store_explicit(&context->formatStatus, NeiroDSPFormatUnsupported, memory_order_release);
    }
}

static void tap_unprepare(MTAudioProcessingTapRef tap) {
    NeiroDSPUnprepare(MTAudioProcessingTapGetStorage(tap));
}

static void tap_process(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags flags,
                         AudioBufferList *buffers, CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
    NeiroDSPContext *context = MTAudioProcessingTapGetStorage(tap);
    *framesOut = 0;
    *flagsOut = 0;
    if (requested < 0 || requested > UINT32_MAX) {
        atomic_fetch_add_explicit(&context->invalidBufferCount, 1, memory_order_relaxed);
        return;
    }
    MTAudioProcessingTapFlags sourceFlags = 0;
    OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, &sourceFlags, NULL, framesOut);
    *flagsOut = sourceFlags;
    if (status != noErr) {
        atomic_store_explicit(&context->sourceError, status, memory_order_relaxed);
        *framesOut = 0;
        return;
    }
    /* 成功取源即清除上一次的瞬时错误，避免诊断轮询把历史状态当作持续故障。 */
    atomic_store_explicit(&context->sourceError, 0, memory_order_relaxed);
    if (*framesOut < 0 || *framesOut > requested) {
        atomic_fetch_add_explicit(&context->invalidBufferCount, 1, memory_order_relaxed);
        *framesOut = 0;
        return;
    }
    if (!context->prepared) return; /* Explicitly reported unsupported format passes through. */
    if (buffers->mNumberBuffers != 2 || buffers->mBuffers[0].mNumberChannels != 1 ||
        buffers->mBuffers[1].mNumberChannels != 1 ||
        buffers->mBuffers[0].mDataByteSize % sizeof(float) || buffers->mBuffers[1].mDataByteSize % sizeof(float)) {
        atomic_fetch_add_explicit(&context->invalidBufferCount, 1, memory_order_relaxed);
        *framesOut = 0;
        return;
    }
    /* StartOfStream includes seek/discontinuity; preserve source EndOfStream unchanged. */
    bool discontinuity = ((flags | sourceFlags) & kMTAudioProcessingTapFlag_StartOfStream) != 0;
    if (!NeiroDSPProcessPlanar(context, buffers->mBuffers[0].mData, buffers->mBuffers[1].mData,
                               (uint32_t)*framesOut, buffers->mBuffers[0].mDataByteSize / sizeof(float),
                               buffers->mBuffers[1].mDataByteSize / sizeof(float), discontinuity)) {
        *framesOut = 0;
    }
}

MTAudioProcessingTapRef NeiroDSPCreateTap(NeiroDSPContext *context, OSStatus *statusOut) {
    if (statusOut) *statusOut = paramErr;
    if (!context || !statusOut || atomic_load_explicit(&context->tapCreated, memory_order_relaxed) ||
        NeiroDSPIsFinalized(context)) return NULL;
    MTAudioProcessingTapRef tap = NULL;
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = context,
        .init = tap_init,
        .finalize = tap_finalize,
        .prepare = tap_prepare,
        .unprepare = tap_unprepare,
        .process = tap_process
    };
    OSStatus status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
    if (status == noErr && tap) {
        atomic_store_explicit(&context->tapCreated, true, memory_order_relaxed);
    } else {
        if (tap) CFRelease(tap);
        tap = NULL;
        if (status == noErr) status = memFullErr;
    }
    *statusOut = status;
    return tap;
}
#endif
