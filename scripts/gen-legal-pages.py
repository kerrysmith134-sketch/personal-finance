#!/usr/bin/env python3
"""从 `LegalText.swift`（单一来源）生成可发布的静态法律页。

用法：
    python3 scripts/gen-legal-pages.py

为什么需要它：
- App Store Connect 要求填一个 **https 的隐私政策链接**，而政策正文在 Swift 里
  （好处是 App 内可离线读、且与代码行为由测试守着一致）；
- 直接复制会腐烂：政策改了、网页没改，审核员看到的和 App 内读到的就不是一份。
- 所以：脚本生成 + 测试比对（`testPublishedLegalPagesMatchSource`），
  任何一侧漂移都会让门禁失败。

生成结果（`privacy/` 目录）可直接推到 GitHub Pages：
    git subtree split / push 到 gh-pages，或整个目录拷到任意静态托管。
"""
import html
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Sources" / "YuzhangProduct" / "LegalText.swift"
OUT_DIR = ROOT / "privacy"

CSS = """
:root { color-scheme: light dark; }
* { box-sizing: border-box; }
body {
  margin: 0; padding: 2rem 1.25rem 4rem;
  font: 16px/1.75 -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif;
  max-width: 44rem; margin-inline: auto;
  -webkit-text-size-adjust: 100%;
}
header { margin-bottom: 1.75rem; }
h1 { font-size: 1.5rem; margin: 0 0 .25rem; line-height: 1.3; }
.meta { font-size: .8125rem; opacity: .6; }
p, li { overflow-wrap: anywhere; }
main > p:first-of-type {
  font-weight: 600; font-size: 1.0625rem;
}
ul { padding-left: 1.25rem; }
li { margin: .3rem 0; }
nav { margin-top: 2.5rem; padding-top: 1.25rem; border-top: 1px solid rgba(128,128,128,.25); font-size: .875rem; }
nav a { opacity: .75; }
footer { margin-top: 1.5rem; font-size: .8125rem; opacity: .5; }
@media (prefers-color-scheme: dark) {
  body { background: #000; color: #eee; }
}
"""

PAGE = """<!DOCTYPE html>
<html lang="zh-Hans">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="index,follow">
<title>{title}</title>
<style>{css}</style>
</head>
<body>
<header>
  <h1>{heading}</h1>
  <p class="meta">{meta}</p>
</header>
<main>
{body}
</main>
<nav>{nav}</nav>
<footer>本页由 <code>scripts/gen-legal-pages.py</code> 从 <code>LegalText.swift</code> 生成，
与 App 内显示的文本同源；两者不一致会让门禁失败。</footer>
</body>
</html>
"""


def constant(src: str, name: str) -> str:
    m = re.search(rf'public static let {name} = "([^"]*)"', src)
    return m.group(1) if m else ""


def raw_block(src: str, name: str) -> str:
    m = re.search(rf'public static let {name} = """\n(.*?)\n    """', src, re.S)
    if not m:
        raise SystemExit(f"找不到 {name} 的三引号正文")
    body = m.group(1)
    # Swift 字符串插值换成真实值（版本/日期常量）
    body = body.replace(r"\(privacyPolicyVersion)", constant(src, "privacyPolicyVersion"))
    body = body.replace(r"\(privacyPolicyEffectiveDate)", constant(src, "privacyPolicyEffectiveDate"))
    body = body.replace(r"\(termsOfServiceVersion)", constant(src, "termsOfServiceVersion"))
    body = body.replace(r"\(termsOfServiceEffectiveDate)", constant(src, "termsOfServiceEffectiveDate"))
    return body.strip("\n")


def render(text: str) -> str:
    """把纯文政策渲染成 HTML。

    逐行处理（不是按空行分块）：源文本里「一、我们不收集什么」这类节标题与它下面的
    `·` 列表项之间**没有空行**，按块处理会把整节挤成一个巨型段落。
    规则：
      · `·` 开头 → 列表项（续行并入同项）
      · 节标题（「一、」「1)」等）→ 收尾列表后单独成段
      · 其余行 → 与续行合并成段落
    """
    out: list[str] = []
    list_open = False
    paragraph: list[str] = []

    def flush_paragraph() -> None:
        nonlocal paragraph
        if paragraph:
            out.append(f"<p>{emit(' '.join(paragraph))}</p>")
            paragraph = []

    def close_list() -> None:
        nonlocal list_open
        if list_open:
            out.append("</ul>")
            list_open = False

    heading_re = re.compile(r"^[一二三四五六七八九十]+、|^\d+\)|^[a-z]\.")

    def emit(text_: str) -> str:
        """转义后把 `**强调**` 变成 <strong>（政策正文用它标关键承诺）。"""
        escaped = html.escape(text_)
        return re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", escaped)

    for raw in text.split("\n"):
        line = raw.rstrip()
        stripped = line.strip()
        if not stripped:
            flush_paragraph()
            close_list()
            continue

        if stripped.startswith("·"):
            flush_paragraph()
            if not list_open:
                out.append("<ul>")
                list_open = True
            list_indent = len(line) - len(line.lstrip())
            out.append(f"<li>{emit(stripped[1:].strip())}</li>")
            continue

        if heading_re.match(stripped):
            flush_paragraph()
            close_list()
            out.append(f"<p>{emit(stripped)}</p>")
            continue

        # 列表项的**续行**：源文本约定续行比列表项缩进更深（项 4 空格、续行 6 空格）。
        # 同深或更浅的非列表行 = 新段落，收尾列表另起。
        # 宁可把续行断成段落，也不能把整段吞进最后一个 <li>。
        indent = len(line) - len(line.lstrip())
        if list_open and indent > list_indent:
            out[-1] = out[-1].removesuffix("</li>") + emit(stripped) + "</li>"
            continue

        flush_paragraph()
        close_list()
        paragraph.append(stripped)

    flush_paragraph()
    close_list()
    return "\n".join(out)


def heading_of(text: str) -> tuple[str, str]:
    """首行形如「语账 · 隐私政策（v1.0，生效日期 2026-10-10）」。"""
    first = text.split("\n", 1)[0].strip()
    return first, first


def build(name: str, title: str, nav: str) -> str:
    src = SOURCE.read_text(encoding="utf-8")
    text = raw_block(src, name)
    heading, _ = heading_of(text)
    # 首行已经是标题，正文里去掉它，改用 <h1> 展示
    body_text = text.split("\n", 1)[1].strip() if "\n" in text else ""
    body = render(body_text)
    version = constant(src, f"{name}Version")
    effective = constant(src, f"{name}EffectiveDate")
    return PAGE.format(
        title=html.escape(title),
        css=CSS,
        heading=html.escape(heading),
        meta=html.escape(f"版本 {version} · 生效日期 {effective}"),
        body=body,
        nav=nav,
    )


def main() -> int:
    if not SOURCE.exists():
        print(f"✗ 找不到 {SOURCE}", file=sys.stderr)
        return 1
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    pages = {
        "index.html": build(
            "privacyPolicy", "语账 · 隐私政策",
            '<a href="terms-of-service.html">用户协议</a>',
        ),
        "terms-of-service.html": build(
            "termsOfService", "语账 · 用户协议",
            '<a href="index.html">隐私政策</a>',
        ),
    }
    for filename, content in pages.items():
        (OUT_DIR / filename).write_text(content, encoding="utf-8")
        print(f"  写入 privacy/{filename}（{len(content)} 字节）")
    print("✅ 法律页已生成（推到 GitHub Pages 即可作为 ASC 的 https 链接）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
