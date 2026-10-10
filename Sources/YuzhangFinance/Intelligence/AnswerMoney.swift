import Foundation
import YuzhangShared

/// 把金额嵌进答案文案的**唯一入口**。
///
/// 为什么必须只有一处：此前三个引擎各写了一份同名 helper，于是"再补一个 ¥"这种错误
/// 谁都没发现——屏幕上出现的是「本月已支出 ¥¥169.10」，28 处调用点全中招。
/// 名字叫 `money` 而不是 `minor`，就是为了在调用点一眼看出**返回值自带货币符号**：
/// `money(x)` → `¥169.10`，所以不能再写 `"¥\(money(x))"`。
/// （`yuan(_:)` / `approxMinor(_:)` 返回的是**裸数字**，那些地方需要自己写 ¥。）
func money(_ minorUnits: Int64) -> String { MoneyText.format(minor: minorUnits) }
