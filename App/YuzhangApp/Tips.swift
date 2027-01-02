import SwiftUI
import YuzhangProduct
import TipKit

// 渐进引导（NN/g 渐进披露 + Apple TipKit）：把「还有这个功能」交给系统在恰当时机说出来，
// 而不是培训用户或堆按钮。原则：只在用户已经产生相关意图时提示，最多 3 条，绝不打扰。

/// 语音记账：用户第一次进首页时提示「按住说话也能记账」。
struct VoiceRecordTip: Tip {
    var title: Text { Text("说话也能记账") }
    var message: Text? { Text("按住麦克风说「昨天咖啡 35」，语账自动解析成账单。不方便说话时可以打字，效果一样。") }
    var image: Image? { Image(systemName: YZGlyph.waveform.symbol) }
}

/// 票据识别：有文字输入但没用过扫码时提示。
struct ScanReceiptTip: Tip {
    var title: Text { Text("拍小票也能记") }
    var message: Text? { Text("点相机图标选一张小票照片，语账读出金额和商户，你只需确认。") }
    var image: Image? { Image(systemName: YZGlyph.docTextViewfinder.symbol) }
}

/// 问语账：进入 Ask 页提示可以直接问开放问题。
struct AskAnythingTip: Tip {
    var title: Text { Text("可以问得很随意") }
    var message: Text? { Text("「这个月过得紧不紧」「能不能买 3000 的电脑」——语账会自己查账本再回答，并告诉你依据。") }
    var image: Image? { Image(systemName: YZGlyph.sparkles.symbol) }
}

/// 曲线可交互：现金流曲线提示长按查看某一天。
struct ChartScrubTip: Tip {
    var title: Text { Text("曲线可以摸") }
    var message: Text? { Text("长按现金流曲线任意位置，看那一天的预计余额。") }
    var image: Image? { Image(systemName: YZGlyph.handPointUpLeft.symbol) }
}
