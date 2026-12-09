import SwiftUI

/// 音效模块静态文案键索引，与 `tools/check_localization_keys.py` 的校验清单保持同步。
/// （全量四表对称与翻译校验见 `tools/check_strings_and_dimensions.py` 与 `tools/test_localization_keys.sh`。）
enum AudioEffectsLocalization {
    /// 静态界面文案键（中文原文即键）。
    static let newKeys: [String] = [
        // 预设系统
        "音效预设", "低切滤波", "细节处理",
        "预设保存当前全部音效设置 切换后仍可继续微调",
        "滤除 45 赫兹以下的次声与直流漂移 不受均衡器开关影响",
        "还没有自定义预设", "自定义预设", "保存为预设", "预设名称",
        "例如：深夜耳语", "保存的是当前全部音效设置 之后可一键切换",
        "名称不可用 请换一个", "删除预设 %@",
        // 限制器与交叉馈送
        "交叉馈送", "把对侧低频轻微混入本侧 减轻长时间戴耳机的疲劳 仅耳机有效",
        "峰值限制器", "把超出天花板的瞬态压回 避免爆音 有 5 毫秒前瞻",
        // 消齿音与底噪门
        "消齿音", "只压低刺耳的齿音与气声 元音音色保持不变",
        "底噪门", "人声停顿处再压低底噪 带迟滞平滑 不会忽有忽无",
        // 十段均衡器
        "十段均衡器",
        "轻点应用，左滑可删除",
        "把当前全部音效设置保存成一个新预设",
        "再次轻点可应用这一条",
        // 2D 声像摇杆
        "声像摇杆",
        "左右平衡：%@，声场宽度：%@",
        "轻点或拖动调整声场，双击复位",
        "双击复位",
        "声像摇杆坐标无效，已忽略本次调整。",
    ]

    /// 枚举派生文案的键；修改枚举时须同步更新各语言 `.strings` 表。
    /// 只取键本身（`nameKey` / `detailKey`），不取按当前语言解析后的文本。
    static var enumDerivedKeys: [String] {
        AudioEffectFactoryPreset.allCases.flatMap { [$0.nameKey, $0.detailKey] }
    }

    /// 全部校验键。
    static var allKeys: [String] { newKeys + enumDerivedKeys }
}
