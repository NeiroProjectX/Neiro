#ifndef NEIRO_AUDIO_DSP_CORE_H
#define NEIRO_AUDIO_DSP_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __clang__
#define NEIRO_DSP_NULLABLE _Nullable
#else
#define NEIRO_DSP_NULLABLE
#endif

#ifdef __APPLE__
#include <MediaToolbox/MediaToolbox.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define NEIRO_DSP_EQ_BANDS 10
/* 一个 vDSP_biquadm 矩阵的 section 数：10 段用户 EQ + 低切 + 消齿音 + 2 个预留。
 * 预留而不立刻启用，是为了让后续阶段只改系数、不再改矩阵形状（改形状要重建 setup）。 */
#define NEIRO_DSP_EQ_SECTIONS 14
/* 各 section 在系数数组里的槽位，每个占 b0,b1,b2,a1,a2 五个 double。 */
#define NEIRO_DSP_SECTION_LOW_CUT 10
#define NEIRO_DSP_SECTION_DE_ESSER 11
#define NEIRO_DSP_COEFFICIENT_COUNT (NEIRO_DSP_EQ_SECTIONS * 5)

typedef struct NeiroDSPContext NeiroDSPContext;

typedef struct {
    uint32_t revision;
    bool enabled;
    float balance;
    int32_t channelMode; /* 0 normal, 1 swap, 2 left source, 3 right source, 4 mono */
    float gainDB;
    bool eqEnabled;
    float eqDB[NEIRO_DSP_EQ_BANDS];
    bool lowCutEnabled;
    /* 前瞻砖墙限制器：天花板 -0.3 dBFS、前瞻 5 ms、释放 150 ms，
     * 由 `NeiroDSPSettings.limiterEnabled` 一个开关控制（三项参数是听觉与
     * 数值安全的折中，不需要用户调）。 */
    bool limiterEnabled;
    bool volumeThresholdEnabled;
    int32_t volumeThresholdMode; /* 0 RMS range, 1 RMS normalization; not LUFS. */
    float volumeLowerDB;
    float volumeUpperDB;
    float volumeTargetDB;
    float volumeMaxBoostDB;
    int32_t sceneMode; /* 0 off, 1 bathroom, 2 under blanket, 3 telephone */
    float sceneMix;
    float stereoWidth; /* Mid/side: 0 mono, 1 unchanged, 2 widened. */
    bool orbitEnabled;
    float orbitSpeed; /* Degrees/second, 0...90. Amplitude panning, not HRTF. */
    float orbitDepth;
    /* BS2B 交叉馈送：对侧信号经低通后混入本侧，降低长时间戴耳机收听的疲劳。
     * 参数取 libbs2b 的默认档（截止 700 Hz / 馈送 4.5 dB），见 AudioDSPCore.c。 */
    bool crossfeedEnabled;
    /* 动态消齿音：4 kHz 以上分带，按 6.5 kHz 侧链能量动态压低高频段。
     * 阈值 -30 dBFS 是按"齿音必然超过、元音必不触发"标定出来的（见 tools/audio_dsp_tests.c）。 */
    bool deEsserEnabled;
    /* 底噪扩展门：低于 -54 dBFS 时向下扩展（2:1，最多 30 dB），带 6 dB 迟滞防止开合抖动。 */
    bool expanderEnabled;
} NeiroDSPSettings;

enum {
    NeiroDSPFormatUnknown = 0,
    NeiroDSPFormatSupported = 1,
    NeiroDSPFormatUnsupported = 2
};

typedef struct {
    uint32_t processCount;
    uint32_t processedFrames;
    uint32_t limitedFrames;
    uint32_t appliedRevision;
    uint32_t formatStatus;
    int32_t sourceError;
    uint32_t invalidSampleCount;
    uint32_t invalidBufferCount;
    uint32_t unsupportedEQMask;
    uint32_t capturedFrames;
    double sampleRate;
    float outputPeak;
    bool needsCoefficientRefresh;
    bool finalized;
} NeiroDSPDiagnostics;

/* Control thread only. Invalid settings fail without replacing the current target.
 * SAFETY: One producer and one serialized audio lane each own a slot; the third
 * slot exchanges ownership with acquire/release ordering. Callers must preserve these lanes.
 * captureCapacity == 0 disables the bounded, one-shot output capture used by tests. */
NeiroDSPSettings NeiroDSPDefaultSettings(void);
NeiroDSPContext * NEIRO_DSP_NULLABLE NeiroDSPCreate(const NeiroDSPSettings * NEIRO_DSP_NULLABLE settings, uint32_t captureCapacity);
bool NeiroDSPPublish(NeiroDSPContext * NEIRO_DSP_NULLABLE context, const NeiroDSPSettings * NEIRO_DSP_NULLABLE settings);
NeiroDSPDiagnostics NeiroDSPReadDiagnostics(const NeiroDSPContext * NEIRO_DSP_NULLABLE context);
bool NeiroDSPIsFinalized(const NeiroDSPContext * NEIRO_DSP_NULLABLE context);
/* SAFETY: After a tap is created, observe IsFinalized before releasing its context.
 * Before successful tap creation, the control thread may destroy it directly. Never destroy in callbacks. */
void NeiroDSPDestroy(NeiroDSPContext * NEIRO_DSP_NULLABLE context);
uint32_t NeiroDSPCopyCapture(const NeiroDSPContext * NEIRO_DSP_NULLABLE context,
                             float * NEIRO_DSP_NULLABLE left, float * NEIRO_DSP_NULLABLE right,
                             uint32_t capacity);

/* Serialized audio lane; no allocation, deallocation, locks, or dispatch.
 * ProcessPlanar returns false for invalid buffers/unprepared format, never truncates.
 * Discontinuity discards filter history and starts at the most recent settings. */
bool NeiroDSPPrepare(NeiroDSPContext * NEIRO_DSP_NULLABLE context, double sampleRate);
void NeiroDSPUnprepare(NeiroDSPContext * NEIRO_DSP_NULLABLE context);
bool NeiroDSPProcessPlanar(NeiroDSPContext * NEIRO_DSP_NULLABLE context,
                           float * NEIRO_DSP_NULLABLE left, float * NEIRO_DSP_NULLABLE right,
                           uint32_t frames, uint32_t leftCapacity, uint32_t rightCapacity,
                           bool discontinuity);
void NeiroDSPFinalize(NeiroDSPContext * NEIRO_DSP_NULLABLE context);

/* Canonical coefficient formula: NEIRO_DSP_EQ_SECTIONS sections, b0,b1,b2,a1,a2 per section.
 * Feedback coefficients keep their cookbook signs; y subtracts a1/a2 terms.
 * The first NEIRO_DSP_EQ_BANDS sections are the user EQ; the remaining slots carry
 * fixed filters (low cut, de-esser, reserved) and stay identity until they are written. */
bool NeiroDSPComputeEQ(const float * NEIRO_DSP_NULLABLE gains, double sampleRate,
                       double * NEIRO_DSP_NULLABLE coefficients, uint32_t * NEIRO_DSP_NULLABLE unsupportedMask);

/* 六段时代的增益映射到十段频点。旧 6 段是 [60, 250, 1k, 4k, 8k, 16k]，
 * 它们是十段表 [31, 60, 125, 250, 500, 1k, 2k, 4k, 8k, 16k] 的偶/奇下标；
 * 直接搬过去不会改变原有曲线的形状与音色，其余新频点补零。
 * 放在 C 侧是为了让迁移表和 `kEQFrequencies` 只有一个事实来源。 */
void NeiroDSPMigrateEQGains(const float * NEIRO_DSP_NULLABLE legacyGains,
                            float * NEIRO_DSP_NULLABLE migratedGains);

/* 把 Swift 侧的 `[Float]` 拷进定长的 `NeiroDSPSettings.eqDB`。
 * Swift 不能直接给 C 定长数组字段赋值 `[Float]`，而 `withUnsafeMutablePointer`
 * + `withMemoryRebound` 依赖"元组与数组内存布局相同"这一未承诺的前提；
 * 这里逐元素赋值，既满足编译器也不会绕过 ARC。 */
void NeiroDSPSetEQGains(NeiroDSPSettings * NEIRO_DSP_NULLABLE settings,
                        const float * NEIRO_DSP_NULLABLE gains, uint32_t count);

#ifdef __APPLE__
/* Returns a retained CF tap. Caller owns it. On failure context remains destroyable.
 * Successful creation requires retaining context until finalize is observed. */
MTAudioProcessingTapRef _Nullable NeiroDSPCreateTap(NeiroDSPContext * _Nullable context,
                                                   OSStatus * _Nullable statusOut) CF_RETURNS_RETAINED;
bool NeiroDSPIsSupportedFormat(const AudioStreamBasicDescription * _Nullable format);
#endif

#ifdef __cplusplus
}
#endif
#undef NEIRO_DSP_NULLABLE
#endif
