import SwiftUI

// 分类视觉体系：每个分类有专属符号与色彩（内部 UI 图标化的基础）。
// 命名对齐预置分类（docs/03 seedDefaultCategories）；未知分类回退中性样式。

public struct CategoryVisual: Sendable {
    public let symbol: String
    public let tint: Color

    public init(symbol: String, tint: Color) {
        self.symbol = symbol
        self.tint = tint
    }
}

public enum CategoryVisuals {
    public static func visual(for categoryName: String) -> CategoryVisual {
        switch categoryName {
        case "餐饮": return .init(symbol: "fork.knife", tint: .orange)
        case "咖啡饮品": return .init(symbol: "cup.and.saucer.fill", tint: .brown)
        case "外卖": return .init(symbol: "takeoutbag.and.cup.and.straw.fill", tint: .orange)
        case "交通": return .init(symbol: "car.fill", tint: .blue)
        case "加油": return .init(symbol: "fuelpump.fill", tint: .indigo)
        case "购物": return .init(symbol: "cart.fill", tint: .pink)
        case "日用": return .init(symbol: "basket.fill", tint: .mint)
        case "服饰": return .init(symbol: "tshirt.fill", tint: .purple)
        case "数码": return .init(symbol: "laptopcomputer", tint: .teal)
        case "娱乐": return .init(symbol: "gamecontroller.fill", tint: .purple)
        case "旅行": return .init(symbol: "airplane", tint: .cyan)
        case "医疗": return .init(symbol: "cross.case.fill", tint: .red)
        case "教育": return .init(symbol: "book.fill", tint: .green)
        case "住房": return .init(symbol: "house.fill", tint: .brown)
        case "通讯": return .init(symbol: "antenna.radiowaves.left.and.right", tint: .green)
        case "订阅": return .init(symbol: "creditcard.fill", tint: .indigo)
        case "人情": return .init(symbol: "gift.fill", tint: .pink)
        case "宠物": return .init(symbol: "pawprint.fill", tint: .orange)
        case "运动": return .init(symbol: "figure.run", tint: .green)
        case "其他": return .init(symbol: "ellipsis.circle.fill", tint: .gray)

        // 收入口径（与支出用色区分：收入一律绿系，一眼能分清流入/流出）
        case "工资": return .init(symbol: "banknote.fill", tint: .green)
        case "奖金": return .init(symbol: "sparkles", tint: .green)
        case "报销": return .init(symbol: "doc.text.fill", tint: .mint)
        case "红包": return .init(symbol: "envelope.fill", tint: .red)
        case "退款": return .init(symbol: "arrow.uturn.left", tint: .teal)
        case "理财收益": return .init(symbol: "chart.line.uptrend.xyaxis", tint: .green)
        case "其他收入": return .init(symbol: "plus.circle.fill", tint: .gray)

        default: return .init(symbol: "ellipsis.circle.fill", tint: .gray)
        }
    }
}

/// 分类图标徽章（彩色圆底 + 白色符号）——列表与下钻的统一视觉单元。
public struct CategoryBadge: View {
    let name: String
    var size: CGFloat = 34

    public init(name: String, size: CGFloat = 34) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        let visual = CategoryVisuals.visual(for: name)
        Image(systemName: visual.symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(visual.tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
    }
}
