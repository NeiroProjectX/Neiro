import Foundation
import SwiftUI

// MARK: - 性癖画像与深夜战报（纯函数，仅主站）

/// 十八个收听性癖维度，基于主站标签的中日英关键词匹配归类。
/// 四大正交性癖象限（声学、功能、攻防、人设，各占 25% 配额）。
enum TasteQuadrant: String, CaseIterable, Identifiable, Sendable {
    case acoustic    // 象限 1：声学物理动作（物理听感基础，4 维）
    case functional  // 象限 2：功能玩法指引（情境功能导向，4 维）
    case dynamic     // 象限 3：互动攻防角力（听众视角画像，4 维）
    case archetype   // 象限 4：角色原型人设（审美角色偏好，6 维）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .acoustic: return NeiroLocalization.string("声学物理动作")
        case .functional: return NeiroLocalization.string("功能玩法指引")
        case .dynamic: return NeiroLocalization.string("互动攻防角力")
        case .archetype: return NeiroLocalization.string("角色原型人设")
        }
    }
}

/// 十八个正交性癖维度（四大象限 4×4+6 结构，听众本位画像）。
/// 依据 DLsite maniax 全量官方分类与 asmr.one 428 个中日英双语标签映射字典深度提炼构建。
enum TasteDimension: String, CaseIterable, Sendable, Identifiable {
    // 象限 1：声学物理动作 (4)
    case earCleaning        // 耳掏采耳
    case earLicking         // 耳舐湿音
    case whisperBreath      // 低语吐息
    case manipulation       // 侍弄吞吐

    // 象限 2：功能玩法指引 (4)
    case guidance           // 导管辅导
    case hypnosisMind       // 催眠常识
    case tabooImmoral       // 禁忌背德
    case yuriAffection      // 百合芳菲

    // 象限 3：互动攻防角力 (4)
    case femaleSubmission   // 雌堕绝顶
    case verbalMasochism    // 言语受虐
    case forcedDrain        // 逆推榨精
    case yandereObsession   // 病娇狂爱

    // 象限 4：角色原型人设 (6)
    case pureLove           // 纯爱甘甜
    case gentleHealing      // 温情治愈
    case maternalAffection  // 母性包容
    case childhoodMaiden    // 青梅萌妹
    case devotedServant     // 奉仕侍从
    case nobleLady          // 高岭贵女

    var id: String { rawValue }

    /// 所属象限
    var quadrant: TasteQuadrant {
        switch self {
        case .earCleaning, .earLicking, .whisperBreath, .manipulation:
            return .acoustic
        case .guidance, .hypnosisMind, .tabooImmoral, .yuriAffection:
            return .functional
        case .femaleSubmission, .verbalMasochism, .forcedDrain, .yandereObsession:
            return .dynamic
        case .pureLove, .gentleHealing, .maternalAffection, .childhoodMaiden, .devotedServant, .nobleLady:
            return .archetype
        }
    }

    /// 界面文案的中文键（同时是 `.strings` 的键）。视图层用 `LocalizedStringKey` 渲染。
    var nameKey: String {
        switch self {
        case .earCleaning: return "耳掏采耳"
        case .earLicking: return "耳舐湿音"
        case .whisperBreath: return "低语吐息"
        case .manipulation: return "侍弄吞吐"
        case .guidance: return "导管辅导"
        case .hypnosisMind: return "催眠常识"
        case .tabooImmoral: return "禁忌背德"
        case .yuriAffection: return "百合芳菲"
        case .femaleSubmission: return "雌堕绝顶"
        case .verbalMasochism: return "言语受虐"
        case .forcedDrain: return "逆推榨精"
        case .yandereObsession: return "病娇狂爱"
        case .pureLove: return "纯爱甘甜"
        case .gentleHealing: return "温情治愈"
        case .maternalAffection: return "母性包容"
        case .childhoodMaiden: return "青梅萌妹"
        case .devotedServant: return "奉仕侍从"
        case .nobleLady: return "高岭贵女"
        }
    }

    /// 专属 SF Symbol 图标，各维度互不重复。
    var axisIcon: String {
        switch self {
        case .earCleaning: return "ear"
        case .earLicking: return "drop.fill"
        case .whisperBreath: return "waveform"
        case .manipulation: return "mouth"
        case .guidance: return "timer"
        case .hypnosisMind: return "eye"
        case .tabooImmoral: return "arrow.triangle.branch"
        case .yuriAffection: return "person.2"
        case .femaleSubmission: return "sparkles"
        case .verbalMasochism: return "figure.fall"
        case .forcedDrain: return "flame"
        case .yandereObsession: return "heart.slash"
        case .pureLove: return "heart.fill"
        case .gentleHealing: return "moon.stars"
        case .maternalAffection: return "figure.child"
        case .childhoodMaiden: return "person.crop.circle"
        case .devotedServant: return "fork.knife"
        case .nobleLady: return "crown"
        }
    }

    /// 命中判定用的正则；大小写不敏感，中日文混排，吸收 asmr.one 与 DLsite 官方全量中日标签。
    var pattern: String {
        switch self {
        // --- 象限 1：声学物理动作 ---
        case .earCleaning:
            return "耳かき|耳掃除|梵天|綿棒|竹耳かき|金属耳かき|耳マッサージ|湿性耳垢|乾性耳垢|采耳|掏耳|掏耳朵|棉签采耳|羽毛棒|竹耳勺|金属耳勺|耳清洁|耳部按摩|酥麻掏耳|掏耳助眠"
        case .earLicking:
            return "耳舐め|耳はむ|耳塞ぎ|耳塞ぎ舐め|耳吸い|咀嚼音|水音|スライム|唾液|ぬるぬる|じゅるじゅる|ぐちゅぐちゅ|舔耳|耳舐|吮吸耳廓|湿音|水音|咀嚼音|唾液声|史莱姆|润滑液|黏腻水音|堵耳舔|真空吸耳|口水音"
        case .whisperBreath:
            return "ささやき|囁き|吐息|吐息多め|密着|リップ音|ゼロ距離|息遣い|耳ふー|心音|キス|ディープキス|低语|密着低语|耳语|呢喃|喘息|唇音|换气声|零距离|心跳声|亲吻|接吻|耳边吹气|吹耳朵"
        case .manipulation:
            return "フェラ|フェラチオ|イラマチオ|口内射精|ごっくん|食ザー|手コキ|亀頭責め|パイズリ|玉責め|ご奉仕|乳首責め|乳首|ニプルファック|口交|深喉|真空吞吐|口爆|吞精|食精|手交|打手枪|龟头刺激|龟头责|乳交|乳夹|揉蛋|乳头刺激|乳头交|侍弄"

        // --- 象限 2：功能玩法指引 ---
        case .guidance:
            return "オナサポ|オナニーサポート|オナニー|カウントダウン|焦らし|寸止め|射精管理|射精カウント|射精許可|射精禁止|シコシコ|自慰|自慰帮手|自慰辅助|自慰辅导|导管辅导|导管导师|撸管助手|射精指导|倒计时|寸止|射精管理|射精许可|控射调戏"
        case .hypnosisMind:
            return "催眠|催眠音声|常識改変|洗脳|暗示|トランス|催眠アプリ|催眠術|意識朦朧|催眠|催眠音声|常识改变|常识置换|洗脑|深度催眠|精神控制|潜意识暗示|出神状态|意识恍惚|催眠App"
        case .tabooImmoral:
            return "寝取られ|寝取り|寝取らせ|逆NTR|浮気|不倫|人妻|背徳|インモラル|略奪愛|間男|近親相姦|義母|(?<![A-Za-z])NTR(?![A-Za-z])|被绿|绿别人|逆NTR|出轨|偷情|不伦|人妻|隔壁人妻|略夺爱|背德|近亲相奸|义母"
        case .yuriAffection:
            return "百合|ガールズラブ|(?<![A-Za-z])GL(?![A-Za-z])|レズ|女性同士|姉妹百合|女女|女同|蕾丝|双女主|姐妹亲密|姐妹百合|磨豆腐|少女互慰|少女贴贴"

        // --- 象限 3：互动攻防角力 ---
        case .femaleSubmission:
            return "オホ声|わからせ|連続絶頂|潮吹き|アヘ顔|快楽堕ち|メス堕ち|敗北|敗北ヒロイン|下克上|懇願|絶頂失神|(?<!逆)アナル|(?<!逆)肛交|オホ声|啊哦淫叫|哦齁淫叫|雌叫|阿嘿颜|高潮脸|连续绝顶|连续高潮|潮吹|嘴硬反杀|哭腔求饶|快乐堕落|雌堕|败北认输|玩坏失神"
        case .verbalMasochism:
            return "言葉責め|罵倒|蔑み|足コキ|踏みつけ|嘲笑|ざぁこ|雑魚マゾ|M男向け|ドM|屈辱|羞恥|命令|スパンキング|言语侵犯|言語羞辱|言语羞辱|骂倒|责骂|踩踏|蔑视|嘲笑|杂鱼|ざぁ～こ|抖M向|M男向|屈辱|羞耻|足交|踩脸|践踏|打屁股"
        case .forcedDrain:
            return "男性受け|逆レイプ|搾精|痴女|女上位|逆レ|絶倫|襲われ|搾り取り|童貞狩り|連続射精|サキュバス|淫魔|女性優位|逆アナル|前立腺|逆推|榨精|男性受|女上位|逆强奸|绝伦榨取|强推强上|猎捕童贞|连续榨精|魅魔|榨汁机|女性主导|逆肛交|前列腺刺激"
        case .yandereObsession:
            return "ヤンデレ|束縛|監禁|重い愛|メンヘラ|独占欲|共依存|狂愛|ストーカー|逃がさないよ|狂気の愛|病娇|束缚|监禁|沉重爱意|地雷妹|精神失常|独占欲|极度占有欲|狂爱|跟踪狂|共同依存|逃不掉的爱|痴狂黑化"

        // --- 象限 4：角色原型人设 ---
        case .pureLove:
            return "純愛|ラブラブ|あまあま|いちゃラブ|恋人同士|両想い|イチャイチャ|ハッピーエンド|オールハッピー|同棲|デート|彼女|纯爱|纯爱/甜蜜|甜蜜|甜宠|恋爱日常|情侣|恋人|双向奔赴|卿卿我我|皆大欢喜|同居"
        case .gentleHealing:
            return "癒やし|癒し|睡眠導入|添い寝|ほのぼの|マッサージ|おやすみ|リラックス|疲労回復|お風呂|雨音|焚き火|治愈|助眠哄睡|睡眠导入|陪睡|温馨|舒缓按摩|晚安好梦|放松|疲劳恢复|一起泡澡|闲适日常|雨声助眠|篝火白噪"
        case .maternalAffection:
            return "お姉さん|母性|ママ|お母さん|母親|年上|甘やかし|よしよし|膝枕|おねショタ|ショタおね|包容力|バブみ|母乳|赤ちゃんプレイ|大姐姐|姐姐|母性|母性泛滥|妈妈|母亲|年上|溺爱|摸头乖乖|膝枕|姐姐正太|包容力|婴儿退化|婴儿PLAY|母乳"
        case .childhoodMaiden:
            return "妹|幼馴染|幼なじみ|ツンデレ|後輩|義妹|クーデレ|からかい|同級生|年下|生意気|ギャル|妹妹|义妹|青梅竹马|幼驯染|傲娇|后辈|学妹|酷娇|三无|戏弄逗乐|同级生|同班同学|年下学妹|嘴硬臭屁|辣妹后辈"
        case .devotedServant:
            return "メイド|ナース|看護師|ご主人様|主従|専属|従順|奉仕|看病|専属メイド|家政婦|女仆|护士|白衣天使|主人|主从|主从关系|专属女仆|顺从|奉仕|照顾起居|看护病房|家政妇"
        case .nobleLady:
            return "お嬢様|高飛車|貴族|エルフ|お姫様|令嬢|プライド|高嶺の花|女王様|生徒会長|大小姐|高贵千金|盛气凌人|贵族|精灵|妖精|公主|名门名媛|傲慢尊严|高岭之花|女王大人|学生会长"
        }
    }

    /// 预编译正则并进程内缓存，避免在标签匹配三层循环中重复编译导致卡顿。
    var regex: NSRegularExpression? {
        TasteDimension.regexCacheLock.lock()
        if let cached = TasteDimension.regexCacheStorage[self] {
            TasteDimension.regexCacheLock.unlock()
            return cached
        }
        TasteDimension.regexCacheLock.unlock()
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        TasteDimension.regexCacheLock.lock()
        TasteDimension.regexCacheStorage[self] = compiled
        TasteDimension.regexCacheLock.unlock()
        return compiled
    }

    /// 维度正则的进程级缓存。
    ///
    /// `NSLock` 保护一个 `nonisolated(unsafe)` 的静态字典：正则只写一次、
    /// `NSRegularExpression` 自身线程安全，因此并发读安全，且整个进程只编译 18 次。
    private static let regexCacheLock = NSLock()
    private nonisolated(unsafe) static var regexCacheStorage: [TasteDimension: NSRegularExpression] = [:]
}

/// 契合度档位配色：详情页标签描边、速查仪评分环与档位徽章共用同一套映射。
enum TasteMatchTierColor {
    /// ≥85% 绯红高燃
    static let core = Color(red: 0.95, green: 0.22, blue: 0.28)
    /// 70~84% 暖橙
    static let resonance = Color(red: 1.0, green: 0.55, blue: 0.15)
    /// 50~69% 浅葱蓝
    static let adjacent = Color(red: 0.20, green: 0.72, blue: 0.82)
    /// <50% 柔灰
    static let neutral = Color(white: 0.62)

    static func color(for percent: Int) -> Color {
        switch percent {
        case 85...:   return core
        case 70..<85: return resonance
        case 50..<70: return adjacent
        default:      return neutral
        }
    }
}

/// 画像聚合的时间权重常量。
enum TasteProfileWeights {
    /// 与统计投影共用同一门槛，避免画像与统计页对"有效收听"给出两套口径。
    static let minimumSessionSeconds = ListeningStatistics.minimumProjectionSeconds
    /// 一次高能打点折算的等效收听秒数。取 3 分钟：足以让"反复回听的高能点"压过
    /// 一次性的长时挂机，又不会让少量打点独占整个画像。
    static let bookmarkEquivalentSeconds = 180.0
    /// 癖好雷达与性癖画像统计专用的作品累计收听门槛（5 分钟 = 300 秒）。
    /// 宏观时长统计不受该门槛影响；雷达界面只收录单部作品累计满 5 分钟的记录，
    /// 以排除试听切歌带来的标签污染。
    static let radarMinimumWorkListeningSeconds = 300.0

    // MARK: - 复合多因子得分

    /// 作品数加成系数：`1 + 0.6 · ln(1 + 作品数)`。
    static let workBreadthCoefficient = 0.6
    /// 粘性（活跃天数）加成系数：`1 + 0.3 · ln(1 + 活跃天数)`；权重低于作品数，
    /// 因为跨作品探索的广度比单部作品的粘性更能反映偏好结构。
    ///
    /// 用**活跃天数**而非会话总数：会话数与作品数高度相关（每部作品至少 1 次会话），
    /// 两项同向相乘等于把"广度"计两次。活跃天数与广度解耦，只表达"反复回到同一作品"。
    static let activeDayCoefficient = 0.3
    /// 榜单进度条的**保底长度**：末名也保留可辨宽度，避免多名并列成同一像素高度。
    static let saturationFloor = 0.10
    /// 榜单进度条的**可增长区间**：首名 = floor + span = 0.88。
    static let saturationSpan = 0.78
    /// 榜单进度条压缩指数：`ratio^0.85` 拉开中后段梯度。
    static let saturationExponent = 0.85

    // MARK: - 契合度

    /// 时长参照的兜底值（小时）：画像内无可用时长分布时退回 1 小时。
    static let matchDurationFallbackReferenceHours = 1.0
    /// 未收听作品的时长比例：给中性值而非 0，避免"没听过"造成断崖式扣分。
    static let matchUnlistenedDurationRatio = 0.5

    /// 社团加成乘子的下限：完全陌生的社团只能拿到 `(1 - coefficient)` 的分数。
    static let matchCircleBonusCoefficient = 0.4
    /// 新鲜度衰减的时间常数（天）。口味变化慢，取 120 天：
    /// 半年前的会话权重仍有 `exp(-1.5) ≈ 0.22`，两年前降到 `exp(-6) ≈ 0.002`。
    static let inactivityDecayDays = 120.0
}

/// 单个声优或社团的聚合结果。
struct TasteEntityScore: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let totalSeconds: Double
    let workCount: Int
    /// 各作品去重活跃天数的累加值。
    let activeDays: Int

    /// 复合多因子得分：时长 × 作品广度加成 × 粘性加成。
    var compositeScore: Double {
        TasteProfileScore.compositeScore(seconds: totalSeconds,
                                         workCount: workCount,
                                         activeDays: activeDays)
    }
}

/// 单个细分标签的聚合结果。
struct TasteTagScore: Equatable, Sendable, Identifiable {
    let id: Int
    let name: String
    let totalSeconds: Double
    let workCount: Int
    /// 各作品去重活跃天数的累加值。
    let activeDays: Int

    /// 复合多因子得分，口径同 `TasteEntityScore.compositeScore`。
    var compositeScore: Double {
        TasteProfileScore.compositeScore(seconds: totalSeconds,
                                         workCount: workCount,
                                         activeDays: activeDays)
    }
}

/// 单个维度的雷达得分。
struct TasteDimensionScore: Equatable, Sendable, Identifiable {
    let dimension: TasteDimension
    /// 原始加权秒数，供排序与调试。
    let totalSeconds: Double
    /// 归一化强度 `0...1`：该维度加权秒数占全部维度之和的比例（无平滑，全为 0 时即 0）。
    /// 视图层按相对峰值与名次换算为玉玦弧长，见 `TasteRadarView.ladderFraction`。
    let intensity: Double
    var id: String { dimension.rawValue }
}

/// 作品与本地画像的契合度。
struct TasteMatchScore: Equatable, Sendable {
    /// `0...99`；调用方只在达到展示阈值时呈现，避免用"0% 契合"打击用户。
    let percent: Int
    let matchedTagIDs: [Int]
    let matchedVaIDs: [String]
    /// 是否具备足够的历史画像来给出可信结论。
    let isConfident: Bool
    /// 社团加成强度 `0...1`：作品所属社团在画像社团榜里的相对位置，0 表示陌生社团。
    /// 界面据此展示「社团加成」分项，让用户看得到这一项参与了打分。
    let circleStrength: Double

    static let insufficient = TasteMatchScore(percent: 0, matchedTagIDs: [], matchedVaIDs: [],
                                             isConfident: false, circleStrength: 0)
}

/// 深夜战报中循环次数最高的音轨记录。
struct LateNightLoopedTrack: Equatable, Sendable {
    let hash: String?
    let title: String
    let count: Int
}

/// 全天作息四时段分类（按清晨到深夜作息时序排列，与 `08:00–07:00` 柱图一致）。
enum ListeningRhythmPeriod: String, CaseIterable, Sendable, Equatable {
    /// 清晨（05:00–11:59）
    case morning
    /// 午后（12:00–16:59）
    case afternoon
    /// 傍晚（17:00–21:59）
    case evening
    /// 深夜（22:00–04:59，与 `TasteProfileScore.lateNightHours` 同口径）
    case lateNight

    /// 界面显示本地化键名。
    var titleKey: String {
        switch self {
        case .morning: return "清晨"
        case .afternoon: return "午后"
        case .evening: return "傍晚"
        case .lateNight: return "深夜"
        }
    }

    /// 所属自然小时集合（0...23）。
    var hours: Set<Int> {
        switch self {
        case .morning: return Set(5...11)
        case .afternoon: return Set(12...16)
        case .evening: return Set(17...21)
        case .lateNight: return TasteProfileScore.lateNightHours
        }
    }

    static func period(for hour: Int) -> ListeningRhythmPeriod {
        if TasteProfileScore.lateNightHours.contains(hour) { return .lateNight }
        if (17...21).contains(hour) { return .evening }
        if (12...16).contains(hour) { return .afternoon }
        return .morning
    }
}

/// 全天作息与深夜分布聚合结果。
struct LateNightReport: Equatable, Sendable {
    /// 24 个自然小时的累积收听秒数（索引即小时）。
    let hourSeconds: [Double]
    /// 深夜窗口（含首尾小时）的收听占比 `0...1`。
    let lateNightShare: Double
    /// 深夜窗口内收听时长最高的小时；没有深夜记录时为 `nil`。
    let peakHour: Int?
    /// 循环次数最高的音轨（`trackHash` + 标题 + 次数）；无记录时为 `nil`。
    let topLoopedTrack: LateNightLoopedTrack?
    /// 深夜陪伴最久的声优；无画像或无声优记录时为 `nil`。
    let topLateNightVa: TasteEntityScore?
    /// 深夜陪伴最久的社团；无画像或无社团记录时为 `nil`。
    let topLateNightCircle: TasteEntityScore?
    /// 深夜出现频次最高的标签 Top 10（按时长排序）；无画像时为空数组。
    let topLateNightTags: [TasteTagScore]
    /// 深夜时段听过的作品数量。
    let lateNightWorkCount: Int
    /// 深夜时段的有效会话数量。
    let lateNightSessionCount: Int
    /// 工作日（周一至周五）深夜窗口累计收听秒数。
    let weekdayLateNightSeconds: Double
    /// 工作日深夜峰值小时；无记录时为 `nil`。
    let weekdayLateNightPeakHour: Int?
    /// 周末（周六至周日）深夜窗口累计收听秒数。
    let weekendLateNightSeconds: Double
    /// 周末深夜峰值小时；无记录时为 `nil`。
    let weekendLateNightPeakHour: Int?

    /// 深夜窗口内的累计收听秒数（由 `hourSeconds` 派生，空报告为 0）。
    var lateNightShareSeconds: Double {
        hourSeconds.enumerated()
            .filter { TasteProfileScore.lateNightHours.contains($0.offset) }
            .map(\.element)
            .reduce(0, +)
    }

    /// 某时段累计收听秒数。
    func seconds(for period: ListeningRhythmPeriod) -> Double {
        hourSeconds.enumerated()
            .filter { period.hours.contains($0.offset) }
            .map(\.element)
            .reduce(0, +)
    }

    /// 四时段占比（使用最大余数法保证总时长大于 0 时百分比严格相加为 100%）。
    func periodShares() -> [(period: ListeningRhythmPeriod, seconds: Double, percent: Int)] {
        let periods = ListeningRhythmPeriod.allCases
        let values = periods.map { seconds(for: $0) }
        let total = values.reduce(0, +)
        guard total > 0 else {
            return periods.map { ($0, 0, 0) }
        }
        let exact = values.map { ($0 / total) * 100.0 }
        var floors = exact.map { Int(floor($0)) }
        let remainderCount = max(0, 100 - floors.reduce(0, +))
        let order = exact.enumerated()
            .sorted { ($0.element - Double(floors[$0.offset])) > ($1.element - Double(floors[$1.offset])) }
            .map(\.offset)
        for idx in order.prefix(remainderCount) {
            floors[idx] += 1
        }
        return zip(periods, zip(values, floors)).map { ($0.0, $0.1.0, $0.1.1) }
    }

    static let empty = LateNightReport(
        hourSeconds: Array(repeating: 0, count: 24),
        lateNightShare: 0,
        peakHour: nil,
        topLoopedTrack: nil,
        topLateNightVa: nil,
        topLateNightCircle: nil,
        topLateNightTags: [],
        lateNightWorkCount: 0,
        lateNightSessionCount: 0,
        weekdayLateNightSeconds: 0,
        weekdayLateNightPeakHour: nil,
        weekendLateNightSeconds: 0,
        weekendLateNightPeakHour: nil)
}

/// 主站收听画像的纯函数聚合器。
///
/// 本枚举不访问存储、播放器或网络：调用方负责把 `ListeningSessionRecord`、
/// `SoundBookmark` 与 `WorkTasteMetadata` 准备好，因此所有分支都可直接单元测试。
enum TasteProfileScore {

    /// 深夜窗口定义（含首尾）：22 点至次日 4 点。
    static let lateNightHours: Set<Int> = [22, 23, 0, 1, 2, 3, 4]

    // MARK: - 权重聚合

    /// 计算每部作品的加权收听秒数（有效时长 + 打点等效），支持门槛过滤与新鲜度衰减。
    static func weightedSecondsByWork(sessions: [ListeningSessionRecord],
                                      bookmarkCounts: [Int: Int] = [:],
                                      minimumWorkSeconds: Double = 0.0,
                                      referenceDate: Date? = nil) -> [Int: Double] {
        var totals: [Int: Double] = [:]
        let decayDays = TasteProfileWeights.inactivityDecayDays
        for session in ListeningStatistics.projected(sessions) {
            guard session.workID > 0 else { continue }
            let seconds = safe(session.listenSeconds)
            guard seconds > 0 else { continue }
            if let referenceDate {
                let anchor = session.endedAt ?? session.lastActiveAt
                let days = max(0, referenceDate.timeIntervalSince(anchor) / 86_400)
                totals[session.workID, default: 0] += seconds * exp(-days / decayDays)
            } else {
                totals[session.workID, default: 0] += seconds
            }
        }
        for (workID, count) in bookmarkCounts where workID > 0 && count > 0 {
            totals[workID, default: 0] += Double(count) * TasteProfileWeights.bookmarkEquivalentSeconds
        }
        if minimumWorkSeconds > 0 {
            return totals.filter { $0.value >= minimumWorkSeconds }
        }
        return totals
    }

    // MARK: - 实体榜

    /// 实体复合多因子得分：结合时长、作品广度对数加成与活跃天数粘性对数加成。
    static func compositeScore(seconds: Double, workCount: Int, activeDays: Int) -> Double {
        let safeSeconds = safe(seconds)
        guard safeSeconds > 0 else { return 0 }
        let breadth = 1 + TasteProfileWeights.workBreadthCoefficient * log(1 + Double(max(0, workCount)))
        let stickiness = 1 + TasteProfileWeights.activeDayCoefficient * log(1 + Double(max(0, activeDays)))
        return safeSeconds * breadth * stickiness
    }

    /// 计算相对榜首的平滑进度条占比（非线性幂次压缩，带保底可见度）。
    static func saturatedRatio(_ score: Double, topScore: Double) -> Double {
        guard topScore > 0, score > 0 else { return TasteProfileWeights.saturationFloor }
        let normalized = min(1.0, score / topScore)
        return TasteProfileWeights.saturationFloor
            + TasteProfileWeights.saturationSpan * pow(normalized, TasteProfileWeights.saturationExponent)
    }

    /// 统计每部作品按自然日去重的活跃收听天数，衡量用户长期粘性。
    static func activeDaysByWork(sessions: [ListeningSessionRecord],
                                 calendar: Calendar = .current) -> [Int: Int] {
        var days: [Int: Set<Date>] = [:]
        for session in ListeningStatistics.projected(sessions) {
            guard session.workID > 0, safe(session.listenSeconds) > 0 else { continue }
            let day = calendar.startOfDay(for: session.startedAt)
            days[session.workID, default: []].insert(day)
        }
        return days.mapValues(\.count)
    }

    /// 按复合得分聚合声优榜（降序，同分按名称稳定排序）。
    ///
    /// `activeDaysByWork` 只影响粘性加成；不传时该项退化为 1。
    static func vaScores(weightedSeconds: [Int: Double],
                         metadata: [WorkTasteMetadata],
                         activeDaysByWork: [Int: Int] = [:]) -> [TasteEntityScore] {
        var totals: [String: Double] = [:]
        var names: [String: String] = [:]
        var works: [String: Set<Int>] = [:]
        var dayTotals: [String: Int] = [:]
        for record in metadata {
            guard let weight = weightedSeconds[record.workID], weight > 0 else { continue }
            let workDays = activeDaysByWork[record.workID] ?? 0
            for va in record.vas {
                totals[va.id, default: 0] += weight
                names[va.id] = va.name
                works[va.id, default: []].insert(record.workID)
                dayTotals[va.id, default: 0] += workDays
            }
        }
        return totals.map { id, seconds in
            TasteEntityScore(id: id,
                             name: names[id] ?? "",
                             totalSeconds: seconds,
                             workCount: works[id]?.count ?? 0,
                             activeDays: dayTotals[id] ?? 0)
        }
        .sorted { lhs, rhs in
            if lhs.compositeScore != rhs.compositeScore { return lhs.compositeScore > rhs.compositeScore }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// 按复合得分聚合社团榜（降序）。
    static func circleScores(weightedSeconds: [Int: Double],
                             metadata: [WorkTasteMetadata],
                             activeDaysByWork: [Int: Int] = [:]) -> [TasteEntityScore] {
        var totals: [String: Double] = [:]
        var names: [String: String] = [:]
        var works: [String: Set<Int>] = [:]
        var dayTotals: [String: Int] = [:]
        for record in metadata {
            guard let weight = weightedSeconds[record.workID], weight > 0 else { continue }
            let name = record.circleName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let id = record.circleID.map(String.init) ?? name
            totals[id, default: 0] += weight
            names[id] = name
            works[id, default: []].insert(record.workID)
            dayTotals[id, default: 0] += activeDaysByWork[record.workID] ?? 0
        }
        return totals.map { id, seconds in
            TasteEntityScore(id: id,
                             name: names[id] ?? "",
                             totalSeconds: seconds,
                             workCount: works[id]?.count ?? 0,
                             activeDays: dayTotals[id] ?? 0)
        }
        .sorted { lhs, rhs in
            if lhs.compositeScore != rhs.compositeScore { return lhs.compositeScore > rhs.compositeScore }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// 按加权秒数聚合细分标签榜（降序，默认取前 `limit` 条）。
    ///
    /// - filterStopWords: 是否过滤掉 ASMR、环绕音、双声道、全年龄等录音工程与分级停用词（默认 true）
    /// - onlyTasteDimensions: 是否严格限定为命中 18 个性癖维度的标签（默认 false，雷达页中设为 true 确保 Top 20 均为高能性癖词）
    static func tagScores(weightedSeconds: [Int: Double],
                          metadata: [WorkTasteMetadata],
                          limit: Int = 40,
                          filterStopWords: Bool = true,
                          onlyTasteDimensions: Bool = false,
                          activeDaysByWork: [Int: Int] = [:]) -> [TasteTagScore] {
        guard limit > 0 else { return [] }
        var totals: [Int: Double] = [:]
        var names: [Int: String] = [:]
        var works: [Int: Set<Int>] = [:]
        var dayTotals: [Int: Int] = [:]
        for record in metadata {
            guard let weight = weightedSeconds[record.workID], weight > 0 else { continue }
            let workDays = activeDaysByWork[record.workID] ?? 0
            for tag in record.tags {
                if filterStopWords && isStopWord(tag.name) { continue }
                if onlyTasteDimensions && !TasteDimension.allCases.contains(where: { matches($0, tagName: tag.name) }) {
                    continue
                }
                totals[tag.id, default: 0] += weight
                names[tag.id] = tag.name
                works[tag.id, default: []].insert(record.workID)
                dayTotals[tag.id, default: 0] += workDays
            }
        }
        let sorted = totals.map { id, seconds in
            TasteTagScore(id: id,
                          name: names[id] ?? "",
                          totalSeconds: seconds,
                          workCount: works[id]?.count ?? 0,
                          activeDays: dayTotals[id] ?? 0)
        }
        .sorted { lhs, rhs in
            if lhs.compositeScore != rhs.compositeScore { return lhs.compositeScore > rhs.compositeScore }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return Array(sorted.prefix(limit))
    }

    // MARK: - 停用词清洗与雷达图

    /// 属于录音技术、体裁介质或商业评级停用词，供雷达图与默认标签榜过滤非性癖标签。
    private static let stopListRegex = try? NSRegularExpression(
        pattern: "バイノーラル|ダミヘ|(?<![A-Za-z])ASMR(?![A-Za-z])|3D作品|音フェチ|効果音|ボイスドラマ|シチュエーションボイス|ロールプレイ|短編|長編|シリーズもの|全年齢|健全|(?<![A-Za-z])R18(?![A-Za-z])|成人向け|体験版|単体作品|(?<![A-Za-z])AI(?![A-Za-z])|VTuber|東方Project|環繞音|环绕音|双声道立体声|人头麦",
        options: [.caseInsensitive]
    )

    /// 标签是否命中清洗停用词。
    static func isStopWord(_ tag: String) -> Bool {
        let name = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let regex = stopListRegex else { return false }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return regex.firstMatch(in: name, options: [], range: range) != nil
    }

    /// 计算十八个维度的加权秒数与真实全局时间占比。
    ///
    /// **算法设计规范**：
    /// 1. 停用词清洗：过滤环绕音、ASMR、广播剧等非性癖工程元数据；
    /// 2. 真实时间占比：各维度强度基于加权收听秒数占 18 维总秒数比例计算（`total / totalSum`）；
    /// 3. 一个标签命中多个维度时计入全部维度。
    static func dimensionScores(weightedSeconds: [Int: Double],
                                metadata: [WorkTasteMetadata]) -> [TasteDimensionScore] {
        var raw: [TasteDimension: Double] = [:]
        for record in metadata {
            guard let weight = weightedSeconds[record.workID], weight > 0 else { continue }
            for tag in record.tags {
                if isStopWord(tag.name) { continue }
                for dimension in dimensions(forTagName: tag.name) {
                    raw[dimension, default: 0] += weight
                }
            }
        }
        let totalSum = raw.values.reduce(0.0, +)
        return TasteDimension.allCases.map { dimension in
            let total = raw[dimension] ?? 0
            let intensity = totalSum > 0 ? (total / totalSum) : 0.0
            return TasteDimensionScore(dimension: dimension, totalSeconds: total, intensity: intensity)
        }
    }

    /// 单个标签名是否命中某维度。
    static func matches(_ dimension: TasteDimension, tagName: String) -> Bool {
        dimensions(forTagName: tagName).contains(dimension)
    }

    /// 记忆化标签命中的全部维度，避免视图多次重绘期间重复执行 18 维正则匹配。
    static func dimensions(forTagName tagName: String) -> Set<TasteDimension> {
        let name = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        dimensionCacheLock.lock()
        if let cached = dimensionCache[name] {
            dimensionCacheLock.unlock()
            return cached
        }
        dimensionCacheLock.unlock()

        var hit: Set<TasteDimension> = []
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        for dimension in TasteDimension.allCases {
            guard let regex = dimension.regex else { continue }
            if regex.firstMatch(in: name, options: [], range: range) != nil {
                hit.insert(dimension)
            }
        }

        dimensionCacheLock.lock()
        // 容量上限：脏标签名不会把缓存撑爆；命中上限时整体清空，避免复杂的 LRU。
        if dimensionCache.count >= dimensionCacheLimit {
            dimensionCache.removeAll(keepingCapacity: true)
        }
        dimensionCache[name] = hit
        dimensionCacheLock.unlock()
        return hit
    }

    /// 标签名是否命中任意一个维度（供 `coveredWorkCount` 之类的高频判断使用）。
    static func matchesAnyDimension(tagName: String) -> Bool {
        !dimensions(forTagName: tagName).isEmpty
    }

    /// 缓存容量上限；站内标签总量远小于此值。
    private static let dimensionCacheLimit = 4_096
    /// 缓存本身是纯函数结果，用锁保护即可（非 `Sendable` 字典不能直接跨 actor 共享）。
    nonisolated(unsafe) private static var dimensionCache: [String: Set<TasteDimension>] = [:]
    nonisolated(unsafe) private static let dimensionCacheLock = NSLock()

    // MARK: - 契合度

    /// 无任何重合时的中立探索基线，不报 0% 也不用源站星级替代个人契合度。
    static let neutralExplorationPercent = 48
    /// 契合度分母只取画像权重最高的前 N 个标签，避免长尾工程标签稀释得分。
    static let matchDenominatorTagCount = 5
    /// 时长亚线性压缩指数：平衡长短收听作品对权重拉开的区分度。
    static let matchDurationExponent = 0.4

    /// 计算主站作品与本地收听画像的契合度（标签 65%、声优 35%、社团乘子加成及时长调制）。
    static func matchScore(for work: Work,
                           metadata: [WorkTasteMetadata],
                           weightedSeconds: [Int: Double],
                           topTagCount: Int = 20,
                           minimumProfileTags: Int = 1,
                           activeDaysByWork: [Int: Int] = [:],
                           circleScores: [TasteEntityScore] = []) -> TasteMatchScore {
        guard work.sourceMount == nil else { return .insufficient }
        let tags = tagScores(weightedSeconds: weightedSeconds, metadata: metadata,
                             limit: topTagCount, activeDaysByWork: activeDaysByWork)
        let vas = vaScores(weightedSeconds: weightedSeconds, metadata: metadata,
                           activeDaysByWork: activeDaysByWork)
        // 社团加成强度必须提前算：样本不足的早返回分支也要把它带给界面。
        let circleStrength = Self.circleStrength(for: work, circleScores: circleScores)

        let workTagIDs = work.visibleTags.map(\.id)
        let workVaIDs = (work.vas ?? []).map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let tagWeight = Dictionary(tags.map { ($0.id, $0.totalSeconds) }, uniquingKeysWith: +)
        let vaWeight = Dictionary(vas.map { ($0.id, $0.totalSeconds) }, uniquingKeysWith: +)

        // 画像标签按综合得分位次分档加权，下标 0 即第 1 名。
        let tieredTagWeight: [Int: Double] = tags.enumerated().reduce(into: [:]) { result, entry in
            result[entry.element.id] = Self.tierWeight(rank: entry.offset + 1)
        }

        // 只有落在画像 Top N 内的标签才算命中：画像外的标签既不计分也不应抬高重叠判定。
        let matchedTagIDs = workTagIDs.filter { tieredTagWeight[$0] != nil }
        let matchedVaIDs = workVaIDs.filter { vaWeight[$0] != nil }

        // 画像不足或作品无标签/声优时返回中立探索基线，不以源站评分替代个人契合度。
        if tags.count < minimumProfileTags || (workTagIDs.isEmpty && workVaIDs.isEmpty) {
            return TasteMatchScore(
                percent: Self.neutralExplorationPercent,
                matchedTagIDs: matchedTagIDs,
                matchedVaIDs: matchedVaIDs,
                isConfident: false,
                circleStrength: circleStrength
            )
        }
        let denominatorWeight = tags.prefix(Self.matchDenominatorTagCount)
            .enumerated()
            .reduce(0.0) { $0 + Self.tierWeight(rank: $1.offset + 1) }
        let matchedWeight = matchedTagIDs.reduce(0.0) { $0 + (tieredTagWeight[$1] ?? 0) }
        // 以命中的最高梯队封顶：否则作品靠大量 T3 标签堆叠也能拿满分（33 个 T3 即等于 1 个 T1）。
        let bestMatchedTier = matchedTagIDs.compactMap { tieredTagWeight[$0] }.max() ?? 0
        let tierCeiling = min(1.0, bestMatchedTier / Self.tierWeight(rank: 1))
        let rawRecall = denominatorWeight > 0 ? matchedWeight / denominatorWeight : 0.0
        let tagRecall = min(tierCeiling, min(1.0, rawRecall))

        // 时长亚线性压缩以用户自身画像时长中位数为参照，防止长尾或 1 小时阈值使系数饱和；
        // 未收听作品使用中性比例，避免推荐页/搜索页进入的作品在开场即因零权重被低估。
        let referenceHours = Self.profileReferenceHours(weightedSeconds: weightedSeconds)
        let durationRatio: Double
        if let seconds = weightedSeconds[work.id], seconds > 0 {
            durationRatio = min(1.0, seconds / 3600.0 / referenceHours)
        } else {
            durationRatio = TasteProfileWeights.matchUnlistenedDurationRatio
        }
        let durationWeight = pow(durationRatio, Self.matchDurationExponent)

        // 3. 声优命中强度：按画像内最强声优归一。
        let maxUserVaWeight = vas.first?.totalSeconds ?? 1.0
        let matchedMaxVa = matchedVaIDs.compactMap { vaWeight[$0] }.max() ?? 0.0
        let vaStrength = maxUserVaWeight > 0 ? min(1.0, matchedMaxVa / maxUserVaWeight) : 0.0

        let baseScore: Double
        if workVaIDs.isEmpty {
            baseScore = tagRecall
        } else if matchedVaIDs.isEmpty {
            baseScore = tagRecall * 0.85
        } else {
            baseScore = tagRecall * 0.65 + vaStrength * 0.35
        }
        // 4. 社团加成乘子：命中的是你听得最多的社团则不打折，陌生社团按系数衰减。
        //    用乘子而非并列加权项，避免摊薄标签与声优这两个核心信号。
        let rawScore = baseScore * (1 - TasteProfileWeights.matchCircleBonusCoefficient
            + TasteProfileWeights.matchCircleBonusCoefficient * circleStrength)

        let scorePercent = Self.matchPercent(rawScore: rawScore,
                                             durationWeight: durationWeight,
                                             hasOverlap: !matchedTagIDs.isEmpty || !matchedVaIDs.isEmpty)
        let isConfident = (tags.count >= 2 && (!matchedTagIDs.isEmpty || !matchedVaIDs.isEmpty))
        return TasteMatchScore(
            percent: scorePercent,
            matchedTagIDs: matchedTagIDs,
            matchedVaIDs: matchedVaIDs,
            isConfident: isConfident,
            circleStrength: circleStrength
        )
    }

    /// 作品所属社团的画像强度 `0...1`：按画像内最强社团归一；找不到则为 0。
    ///
    /// 社团身份必须与 `circleScores` 的聚合口径完全一致，否则永远匹配不上：
    /// 那里用 `circleID.map(String.init) ?? circleName`，其中 `circleID` 来自
    /// `(work.circleId ?? 0) > 0 ? work.circleId : nil`，`circleName` 取 `work.circleTitle`。
    static func circleStrength(for work: Work, circleScores: [TasteEntityScore]) -> Double {
        guard let key = circleIdentity(for: work),
              let top = circleScores.first?.totalSeconds, top > 0,
              let matched = circleScores.first(where: { $0.id == key })?.totalSeconds else {
            return 0
        }
        return min(1.0, matched / top)
    }

    /// 作品的社团身份键；无社团信息时返回 `nil`。
    static func circleIdentity(for work: Work) -> String? {
        if let id = work.circleId, id > 0 { return String(id) }
        let name = work.circleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 画像作品的时长参照（小时）：取有记录作品时长的中位数，至少 0.1 小时。
    ///
    /// 用中位数而非总量：总量随作品数量增长，会让作品越多、单个作品的相对时长越小。
    static func profileReferenceHours(weightedSeconds: [Int: Double]) -> Double {
        let hours = weightedSeconds.values
            .map { max(0, $0) / 3600.0 }
            .filter { $0 > 0 }
            .sorted()
        guard !hours.isEmpty else {
            return TasteProfileWeights.matchDurationFallbackReferenceHours
        }
        return max(0.1, hours[hours.count / 2])
    }

    /// T1~T4 位次折损权重。
    static func tierWeight(rank: Int) -> Double {
        switch rank {
        case 1...3:   return 3.5
        case 4...10:  return 2.0
        case 11...20: return 1.0
        default:      return 0.2
        }
    }

    /// 三圈层分档到展示百分比。
    ///
    /// 幂次 1.35 让中低命中明显下沉，使三档之间不互相挤压：
    /// - 无重合：固定 48% 中立探索基线
    /// - 有重合：55~74 象限风格共鸣，75~99 核心精准命中
    static func matchPercent(rawScore: Double, durationWeight: Double, hasOverlap: Bool) -> Int {
        guard hasOverlap else { return neutralExplorationPercent }
        // 时长系数在 0.35~1.0 之间调制，避免短时试听被直接压到最低档。
        let durationFactor = 0.35 + 0.65 * durationWeight
        let blended = min(1.0, max(0, rawScore) * durationFactor)
        let curved = min(1.0, pow(blended, 1.35))
        if curved < 0.2 {
            return Int((55 + curved / 0.2 * 19).rounded())
        }
        return Int(min(99, (75 + (curved - 0.2) / 0.8 * 24).rounded()))
    }

    // MARK: - 深夜战报

    /// 按昼夜作息周期展示的小时序列（`08:00` → 次日 `07:00`），避免自然日零点把深夜峰值割裂在图表两端。
    static let circadianDisplayHours: [Int] = Array(8...23) + Array(0...7)

    /// 作息柱状图横轴刻度小时。
    static let circadianTickHours: [Int] = [8, 12, 18, 0, 4, 7]

    /// 生成全天作息与深夜分布报告。
    ///
    /// **口径说明**：Neiro 的生产 `StatisticsDayPolicy.dayBoundaryHour` 恒为 `0`
    /// （自然日），因此这里**不以"逻辑统计日"划分深夜**，而是直接按会话真实时间
    /// 归入 24 个小时桶。这样既不动现有热力图口径，也能真实反映"几点在听"。
    static func lateNightReport(sessions: [ListeningSessionRecord],
                               metadata: [WorkTasteMetadata] = [],
                               calendar: Calendar = .current) -> LateNightReport {
        let projected = ListeningStatistics.projected(sessions)
        guard !projected.isEmpty else { return .empty }

        var hourSeconds = Array(repeating: 0.0, count: 24)
        var weekdayLateBuckets = Array(repeating: 0.0, count: 24)
        var weekendLateBuckets = Array(repeating: 0.0, count: 24)
        var totalSeconds = 0.0
        for session in projected {
            let seconds = safe(session.listenSeconds)
            guard seconds > 0 else { continue }
            // 结束时间缺失时回退至最后活跃时间，保证跨小时切分具备起止锚点。
            let anchor = session.endedAt ?? session.lastActiveAt
            let startHour = calendar.component(.hour, from: session.startedAt)
            let endHour = calendar.component(.hour, from: anchor)
            guard (0...23).contains(startHour), (0...23).contains(endHour) else { continue }
            let hours = startHour == endHour ? [startHour] : spannedHours(from: startHour, to: endHour)
            let share = seconds / Double(max(1, hours.count))
            let isWeekend = calendar.isDateInWeekend(session.startedAt)
            for hour in hours {
                hourSeconds[hour] += share
                if lateNightHours.contains(hour) {
                    if isWeekend {
                        weekendLateBuckets[hour] += share
                    } else {
                        weekdayLateBuckets[hour] += share
                    }
                }
            }
            totalSeconds += seconds
        }

        let lateNightSeconds = hourSeconds.enumerated()
            .filter { lateNightHours.contains($0.offset) }
            .map(\.element)
            .reduce(0, +)
        let lateNightShare = totalSeconds > 0 ? lateNightSeconds / totalSeconds : 0
        let peakHour = peakLateNightHour(from: hourSeconds)
        let weekdayLateNightSeconds = weekdayLateBuckets.reduce(0, +)
        let weekendLateNightSeconds = weekendLateBuckets.reduce(0, +)
        let weekdayLateNightPeakHour = peakLateNightHour(from: weekdayLateBuckets)
        let weekendLateNightPeakHour = peakLateNightHour(from: weekendLateBuckets)

        // 单轨循环榜：同 hash 的会话数与累计时长（按 hash 优先、标题兜底分组）。
        var loopCounts: [String: (count: Int, title: String, seconds: Double)] = [:]
        for session in projected {
            let key = session.trackHash?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else { continue }
            var entry = loopCounts[key] ?? (0, session.trackTitle, 0)
            entry.count += 1
            entry.seconds += safe(session.listenSeconds)
            if entry.title.isEmpty { entry.title = session.trackTitle }
            loopCounts[key] = entry
        }
        let topLooped = loopCounts
            .map { (hash: $0.key, count: $0.value.count, title: $0.value.title, seconds: $0.value.seconds) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                if lhs.seconds != rhs.seconds { return lhs.seconds > rhs.seconds }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            .first

        // 深夜陪伴最久的声优：只统计深夜时段会话对应的作品。
        let lateNightWeights = lateNightWorkWeights(projected: projected, calendar: calendar)
        let lateNightActiveDays = activeDaysByWork(sessions: projected, calendar: calendar)
        let lateNightVa = vaScores(weightedSeconds: lateNightWeights, metadata: metadata,
                                   activeDaysByWork: lateNightActiveDays).first
        // 深夜陪伴社团与高频标签：与声优共用同一份深夜权重，口径完全一致。
        let lateNightCircle = circleScores(weightedSeconds: lateNightWeights, metadata: metadata,
                                           activeDaysByWork: lateNightActiveDays).first
        let lateNightTags = Array(tagScores(weightedSeconds: lateNightWeights, metadata: metadata, limit: 10,
                                            filterStopWords: true, onlyTasteDimensions: true,
                                            activeDaysByWork: lateNightActiveDays))

        return LateNightReport(
            hourSeconds: hourSeconds,
            lateNightShare: lateNightShare,
            peakHour: peakHour,
            topLoopedTrack: topLooped.map { LateNightLoopedTrack(hash: $0.hash, title: $0.title, count: $0.count) },
            topLateNightVa: lateNightVa,
            topLateNightCircle: lateNightCircle,
            topLateNightTags: lateNightTags,
            lateNightWorkCount: lateNightWeights.count,
            lateNightSessionCount: lateNightSessionCount(projected: projected, calendar: calendar),
            weekdayLateNightSeconds: weekdayLateNightSeconds,
            weekdayLateNightPeakHour: weekdayLateNightPeakHour,
            weekendLateNightSeconds: weekendLateNightSeconds,
            weekendLateNightPeakHour: weekendLateNightPeakHour)
    }

    private static func peakLateNightHour(from buckets: [Double]) -> Int? {
        lateNightHours.sorted().compactMap { hour -> (Int, Double)? in
            guard hour >= 0, hour < buckets.count else { return nil }
            let value = buckets[hour]
            return value > 0 ? (hour, value) : nil
        }
        .max { lhs, rhs in lhs.1 < rhs.1 }?.0
    }

    /// 跨小时会话覆盖的小时列表（含首尾），用于把时长均分到每个小时。
    ///
    /// 直方图与深夜榜单**必须共用这一份口径**：否则一条 21:50 开始、跨到 22:00 的会话
    /// 会出现在 22 点的柱子上、计入深夜占比，却在"深夜陪伴社团/作品数/标签"里凭空消失。
    private static func spannedHours(from startHour: Int, to endHour: Int) -> [Int] {
        var hours: [Int] = []
        var cursor = startHour
        while true {
            hours.append(cursor)
            if cursor == endHour || hours.count >= 24 { break }
            cursor = (cursor + 1) % 24
        }
        return hours
    }

    /// 深夜权重：按**实际落在深夜窗口的小时占比**分摊，口径与直方图一致。
    private static func lateNightWorkWeights(projected: [ListeningSessionRecord],
                                            calendar: Calendar) -> [Int: Double] {
        var weights: [Int: Double] = [:]
        for session in projected {
            // 与 `weightedSecondsByWork` 保持一致：workID 非法（<= 0）的会话不参与画像。
            guard session.workID > 0 else { continue }
            let seconds = safe(session.listenSeconds)
            guard seconds > 0 else { continue }
            let share = lateNightShareFraction(of: session, calendar: calendar)
            guard share > 0 else { continue }
            weights[session.workID, default: 0] += seconds * share
        }
        return weights
    }

    /// 单条会话落在深夜窗口的时长占比 `0...1`（按跨越小时数均分，与直方图同源）。
    private static func lateNightShareFraction(of session: ListeningSessionRecord,
                                               calendar: Calendar) -> Double {
        let anchor = session.endedAt ?? session.lastActiveAt
        let startHour = calendar.component(.hour, from: session.startedAt)
        let endHour = calendar.component(.hour, from: anchor)
        guard (0...23).contains(startHour), (0...23).contains(endHour) else { return 0 }
        let hours = startHour == endHour ? [startHour] : spannedHours(from: startHour, to: endHour)
        guard !hours.isEmpty else { return 0 }
        let lateCount = hours.filter { lateNightHours.contains($0) }.count
        return Double(lateCount) / Double(hours.count)
    }

    /// 深夜时段的有效会话数量（按"至少有一半时长落在深夜"计，与权重口径同源）。
    private static func lateNightSessionCount(projected: [ListeningSessionRecord],
                                              calendar: Calendar) -> Int {
        projected.reduce(into: 0) { count, session in
            guard session.workID > 0, safe(session.listenSeconds) > 0 else { return }
            // 阈值 0.5：跨夜会话只有半数以上落在深夜窗口才算"深夜时段"，
            // 避免一条 20:00 开始的长会话因为沾到 22 点就被整条计入。
            if lateNightShareFraction(of: session, calendar: calendar) >= 0.5 { count += 1 }
        }
    }

    // MARK: - 内部

    private static func safe(_ value: Double) -> Double {
        (value.isFinite && value > 0) ? value : 0
    }
}
