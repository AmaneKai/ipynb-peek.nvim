"""Stdlib SSR HTML/Markdown/ANSI/Sanitizer renderer for ipynb-peek."""

from __future__ import annotations

import base64
from collections.abc import Mapping
import html
from html.parser import HTMLParser
import json
import os
import re
from typing import Any
import urllib.parse

import dag

try:
    from pygments import highlight as _pyg_highlight
    from pygments.formatters import HtmlFormatter as _PygHtmlFormatter
    from pygments.lexers import TextLexer as _PygTextLexer
    from pygments.lexers import get_lexer_by_name as _pyg_get_lexer

    HAS_PYGMENTS = True
except Exception:
    HAS_PYGMENTS = False

try:
    import latex2mathml.converter as _latex2mathml

    HAS_LATEX2MATHML = True
except Exception:
    HAS_LATEX2MATHML = False

_TEMPLATE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "page.html")
_FRAMES_JS_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "frames.js")
_SYNC_JS_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sync.js")
_BASE64_RE = re.compile(r"^[A-Za-z0-9+/=]+$")


def apply_carriage_returns(text: str) -> str:
    """Collapse lone \\r overwrites (e.g. tqdm) while preserving \\r\\n."""
    if "\r" not in text:
        return text
    normalized = text.replace("\r\n", "\n")
    out_lines: list[str] = []
    for line in normalized.split("\n"):
        if "\r" not in line:
            out_lines.append(line)
            continue
        parts = line.split("\r")
        chosen = parts[-1] or next((p for p in reversed(parts[:-1]) if p), "")
        out_lines.append(chosen)
    return "\n".join(out_lines)


_ANSI_CSI_RE = re.compile(r"\x1b\[([0-9;]*)([A-Za-z])")
_ANSI_FG = {
    30: "#1f2328", 31: "#cf222e", 32: "#1a7f37", 33: "#9a6700",
    34: "#0969da", 35: "#8250df", 36: "#1b7c83", 37: "#6e7781",
    90: "#6e7781", 91: "#f85149", 92: "#3fb950", 93: "#d29922",
    94: "#58a6ff", 95: "#bc8cff", 96: "#39c5cf", 97: "#f0f6fc",
}
_ANSI_BG = {k + 10: v for k, v in _ANSI_FG.items()}


def strip_ansi(text: str) -> str:
    return _ANSI_CSI_RE.sub("", text)


def _apply_sgr_code(code: int, state: dict[str, Any]) -> None:
    if code == 0:
        state.update(fg=None, bg=None, bold=False, dim=False, italic=False, ul=False)
    elif code == 1:
        state["bold"] = True
    elif code == 2:
        state["dim"] = True
    elif code == 3:
        state["italic"] = True
    elif code == 4:
        state["ul"] = True
    elif code == 22:
        state["bold"] = state["dim"] = False
    elif code == 23:
        state["italic"] = False
    elif code == 24:
        state["ul"] = False
    elif code == 39:
        state["fg"] = None
    elif code == 49:
        state["bg"] = None
    elif code in _ANSI_FG:
        state["fg"] = _ANSI_FG[code]
    elif code in _ANSI_BG:
        state["bg"] = _ANSI_BG[code]


def _sgr_style_str(state: dict[str, Any]) -> str:
    styles: list[str] = []
    if state["fg"]:
        styles.append(f"color:{state['fg']}")
    if state["bg"]:
        styles.append(f"background:{state['bg']}")
    if state["bold"]:
        styles.append("font-weight:700")
    if state["dim"]:
        styles.append("opacity:0.7")
    if state["italic"]:
        styles.append("font-style:italic")
    if state["ul"]:
        styles.append("text-decoration:underline")
    return ";".join(styles)


def ansi_to_html(text: str) -> str:
    """Convert ANSI SGR color/style escapes into escaped HTML spans."""
    if "\x1b" not in text:
        return html.escape(text)
    out: list[str] = []
    state: dict[str, Any] = {
        "fg": None, "bg": None, "bold": False, "dim": False, "italic": False, "ul": False
    }
    open_span = False
    pos = 0

    for match in _ANSI_CSI_RE.finditer(text):
        if match.start() > pos:
            out.append(html.escape(text[pos : match.start()]))
        pos = match.end()
        if match.group(2) != "m":
            continue
        raw_codes = match.group(1).split(";") if match.group(1) else ["0"]
        for tok in raw_codes:
            _apply_sgr_code(int(tok) if tok else 0, state)
        if open_span:
            out.append("</span>")
            open_span = False
        style = _sgr_style_str(state)
        if style:
            out.append(f'<span style="{style}">')
            open_span = True

    if pos < len(text):
        out.append(html.escape(text[pos:]))
    if open_span:
        out.append("</span>")
    return "".join(out)


_ALLOWED_TAGS: frozenset[str] = frozenset(
    {
        "a", "abbr", "b", "blockquote", "br", "caption", "code", "col", "colgroup",
        "dd", "del", "details", "div", "dl", "dt", "em", "figcaption", "figure",
        "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li",
        "mark", "ol", "p", "pre", "q", "s", "samp", "small", "span", "strong",
        "sub", "summary", "sup", "table", "tbody", "td", "tfoot", "th", "thead",
        "tr", "u", "ul",
        "math", "mrow", "mi", "mn", "mo", "msup", "msub", "msubsup", "mfrac",
        "msqrt", "mroot", "mtable", "mtr", "mtd", "mtext", "mspace", "mover",
        "munder", "munderover", "semantics", "annotation",
    }
)
_DROP_CONTENT_TAGS: frozenset[str] = frozenset(
    {"script", "style", "iframe", "object", "embed", "applet", "noscript"}
)
_VOID_TAGS: frozenset[str] = frozenset({"br", "col", "hr", "img"})
_ALLOWED_ATTRS: frozenset[str] = frozenset(
    {
        "align", "alt", "border", "class", "colspan", "dir", "display", "height",
        "href", "id", "rel", "rowspan", "scope", "src", "target", "title",
        "valign", "width", "xmlns",
    }
)
_URL_ATTRS: frozenset[str] = frozenset({"href", "src"})
_SAFE_DATA_IMAGE_RE = re.compile(
    r"^data:image/(png|jpeg|jpg|gif|webp|bmp|svg\+xml)\s*;", re.IGNORECASE
)
# Raw HTML in markdown cells also keeps inline styles; external links always
# open in a new tab, so author targets are dropped.
_MARKDOWN_ATTRS: frozenset[str] = (_ALLOWED_ATTRS - {"rel", "target"}) | {"style"}
# Ids and classes from markdown are namespaced so they never match the page's
# own elements, selectors or script lookups.
_USER_PREFIX = "user-content-"
# Inline styles keep layout and color only: no positioning, no url(), no expressions.
_SAFE_CSS_PROPS: frozenset[str] = frozenset(
    {
        "background-color", "border", "border-collapse", "border-radius", "color",
        "display", "font-size", "font-style", "font-weight", "height", "margin",
        "margin-bottom", "margin-left", "margin-right", "margin-top", "max-height",
        "max-width", "min-width", "padding", "padding-bottom", "padding-left",
        "padding-right", "padding-top", "text-align", "text-decoration",
        "vertical-align", "white-space", "width",
    }
)
_SAFE_CSS_VALUE_RE = re.compile(r"^[#\w\s.,%()+-]+$")
_CSS_FUNCS: frozenset[str] = frozenset({"rgb", "rgba", "hsl", "hsla"})
_CSS_FUNC_RE = re.compile(r"([\w-]+)\s*\(")
_CSS_NUMBER_RE = re.compile(r"(?<![#\w.])(\d*\.?\d+)([a-z%]*)")
_CSS_NEGATIVE_RE = re.compile(r"-[\d.]")
# Largest value accepted per unit. Viewport and unknown units are rejected, as
# are negative values, so a box cannot be sized to the window or pulled over
# neighboring cells.
_CSS_UNIT_MAX: dict[str, float] = {
    "": 1000, "px": 2000, "pt": 1500, "em": 100, "rem": 100, "ex": 200, "ch": 200,
    "%": 1000,
}


def _safe_css_value(value: str) -> bool:
    lowered = value.lower()
    if not _SAFE_CSS_VALUE_RE.match(lowered):
        return False
    if any(fn not in _CSS_FUNCS for fn in _CSS_FUNC_RE.findall(lowered)):
        return False
    # Catches minus signs glued to a number too: "0-300px" is "0 -300px".
    if _CSS_NEGATIVE_RE.search(lowered):
        return False
    for number, unit in _CSS_NUMBER_RE.findall(lowered):
        limit = _CSS_UNIT_MAX.get(unit)
        if limit is None or float(number) > limit:
            return False
    return True


def _sanitize_style(style: str) -> str:
    safe: list[str] = []
    for decl in style.split(";"):
        prop, sep, value = decl.partition(":")
        prop, value = prop.strip().lower(), value.strip()
        if sep and prop in _SAFE_CSS_PROPS and _safe_css_value(value):
            safe.append(f"{prop}: {value}")
    return "; ".join(safe)


def _is_safe_url(url: str, *, allow_data_image: bool = False) -> bool:
    cleaned = re.sub(r"[\x00-\x20]+", "", url).lower()
    if not cleaned:
        return True
    if cleaned.startswith(("javascript:", "vbscript:")):
        return False
    if cleaned.startswith("data:"):
        return allow_data_image and bool(_SAFE_DATA_IMAGE_RE.match(cleaned))
    head = cleaned.split("/", 1)[0].split("#", 1)[0].split("?", 1)[0]
    if ":" in head:
        return cleaned.startswith(("http:", "https:", "mailto:"))
    return True


# Output HTML may frame a local app (Gradio, IPython IFrame) on any port but the
# preview's own; the frame gets a fixed attribute set and its own origin.
_FRAME_SRC_RE = re.compile(
    r"^(https?)://(?:127\.0\.0\.1|localhost)(?::(\d{1,5}))?(?:[/?#][^\x00-\x20\x7f\\]*)?$",
    re.IGNORECASE,
)
_FRAME_SIZE_RE = re.compile(r"^(\d{1,4})(px|%)?$")
_FRAME_SANDBOX = "allow-scripts allow-forms allow-same-origin allow-popups allow-downloads"
_FRAME_STYLE = "display:block;max-width:100%;border:1px solid var(--border);border-radius:4px"


def _local_frame_src(src: str, own_port: int) -> str | None:
    match = _FRAME_SRC_RE.match(src)
    if not match:
        return None
    default_port = 443 if match.group(1).lower() == "https" else 80
    port = int(match.group(2)) if match.group(2) else default_port
    if not 0 < port < 65536 or port == own_port:
        return None
    return src


def _frame_size(value: str | None, default: str) -> str:
    match = _FRAME_SIZE_RE.match((value or "").strip().lower())
    if not match:
        return default
    number, pct = int(match.group(1)), match.group(2) == "%"
    if not 0 < number <= (100 if pct else 2000):
        return default
    return f"{number}%" if pct else str(number)


def _frame_markup(
    attrs: list[tuple[str, str | None]], mode: str, own_port: int, key: str
) -> str:
    """Rebuild an output iframe from its src and size, or a link to it outside the live page."""
    values: dict[str, str] = {}
    for name, value in attrs:
        values.setdefault(name.lower(), value or "")
    src = _local_frame_src(values.get("src", ""), own_port)
    if src is None:
        return ""
    url = html.escape(src, quote=True)
    if mode != "embed":
        return f'<a href="{url}" target="_blank" rel="noopener noreferrer">{url}</a>'
    width = _frame_size(values.get("width"), "100%")
    height = _frame_size(values.get("height"), "500")
    return (
        f'<iframe src="{url}" width="{width}" height="{height}" sandbox="{_FRAME_SANDBOX}" '
        'referrerpolicy="no-referrer" loading="lazy" allow="clipboard-read; clipboard-write" '
        f'style="{_FRAME_STYLE}" data-frame="{html.escape(key, quote=True)}"></iframe>'
    )


def _namespace_attr(name: str, value: str) -> str:
    if name == "id":
        return _USER_PREFIX + value.strip() if value.strip() else ""
    if name == "class":
        return " ".join(_USER_PREFIX + c for c in value.split())
    if name == "href" and value.startswith("#") and len(value) > 1:
        return "#" + _USER_PREFIX + value[1:]
    return value


def _format_safe_attrs(
    tag: str,
    attrs: list[tuple[str, str | None]],
    *,
    markdown: bool = False,
    asset_token: str | None = None,
) -> str:
    allowed = _MARKDOWN_ATTRS if markdown else _ALLOWED_ATTRS
    safe_attrs: list[str] = []
    external_link = False
    for name, value in attrs:
        aname = name.lower()
        if aname.startswith("on") or aname not in allowed:
            continue
        val = value or ""
        allow_img = tag == "img" and aname == "src"
        if aname in _URL_ATTRS and not _is_safe_url(val, allow_data_image=allow_img):
            continue
        if markdown:
            val = _sanitize_style(val) if aname == "style" else _namespace_attr(aname, val)
            if not val and aname in ("class", "id", "style"):
                continue
            if allow_img and asset_token is not None:
                val = _rewrite_asset_url(val, asset_token)
            if tag == "a" and aname == "href" and not val.startswith("#"):
                external_link = True
        safe_attrs.append(f' {aname}="{html.escape(val, quote=True)}"')
    if external_link:
        safe_attrs.append(' target="_blank" rel="noopener"')
    return "".join(safe_attrs)


class _AllowlistSanitizer(HTMLParser):
    def __init__(self, frames: str = "", own_port: int = 0, frame_key: str = "") -> None:
        super().__init__(convert_charrefs=False)
        self.out: list[str] = []
        self._drop_stack: list[str] = []
        self._frames = frames
        self._own_port = own_port
        self._frame_key = frame_key
        self._frame_count = 0

    def _frame(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag == "iframe" and self._frames and not self._drop_stack:
            # the page keeps a running frame across re-renders by this key
            key = f"{self._frame_key}-{self._frame_count}"
            self._frame_count += 1
            self.out.append(_frame_markup(attrs, self._frames, self._own_port, key))

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if t in _DROP_CONTENT_TAGS:
            self._frame(t, attrs)
            self._drop_stack.append(t)
            return
        if self._drop_stack or t not in _ALLOWED_TAGS:
            return
        self.out.append(f"<{t}{self._format_attrs(t, attrs)}>")

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        self._frame(t, attrs)
        if t in _DROP_CONTENT_TAGS or self._drop_stack or t not in _ALLOWED_TAGS:
            return
        self.handle_starttag(t, attrs)
        if t not in _VOID_TAGS:
            self.out.append(f"</{t}>")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if self._drop_stack:
            if self._drop_stack[-1] == t:
                self._drop_stack.pop()
            return
        if t in _ALLOWED_TAGS and t not in _VOID_TAGS:
            self.out.append(f"</{t}>")

    def handle_data(self, data: str) -> None:
        if not self._drop_stack:
            self.out.append(html.escape(data))

    def handle_entityref(self, name: str) -> None:
        if not self._drop_stack:
            self.out.append(f"&{name};")

    def handle_charref(self, name: str) -> None:
        if not self._drop_stack:
            self.out.append(f"&#{name};")

    def _format_attrs(self, tag: str, attrs: list[tuple[str, str | None]]) -> str:
        return _format_safe_attrs(tag, attrs)


class _MarkdownSanitizer(_AllowlistSanitizer):
    """Raw HTML in markdown cells, with markdown attribute rules.

    Unmatched end tags are dropped. open_tags holds the elements still open and
    is shared by the HTML blocks of one cell, so markdown between them nests as
    in Jupyter; render_markdown closes what is left at the cell end.
    """

    def __init__(self, open_tags: list[str], asset_token: str | None) -> None:
        super().__init__()
        self.open_tags = open_tags
        self._asset_token = asset_token

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if not self._drop_stack and t in _ALLOWED_TAGS and t not in _VOID_TAGS:
            self.open_tags.append(t)
        super().handle_starttag(tag, attrs)

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.handle_starttag(tag, attrs)
        self.handle_endtag(tag)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if self._drop_stack:
            super().handle_endtag(tag)
            return
        if t not in self.open_tags:
            return
        while True:
            top = self.open_tags.pop()
            self.out.append(f"</{top}>")
            if top == t:
                return

    def _format_attrs(self, tag: str, attrs: list[tuple[str, str | None]]) -> str:
        return _format_safe_attrs(tag, attrs, markdown=True, asset_token=self._asset_token)


def sanitize_html(
    raw_html: str, *, frames: str = "", own_port: int = 0, frame_key: str = ""
) -> str:
    """Sanitize untrusted HTML using an allowlist HTMLParser.

    Iframes are dropped unless frames is "embed" (a sandboxed frame) or "link";
    either way only http(s) sources on loopback, never on own_port, survive.
    Embedding needs a known own_port; frame_key names the output the frames
    come from.
    """
    if frames == "embed" and own_port <= 0:
        frames = "link"
    parser = _AllowlistSanitizer(frames, own_port, frame_key)
    parser.feed(raw_html)
    parser.close()
    return "".join(parser.out)


def _sanitize_markdown_html(raw_html: str, asset_token: str | None, open_tags: list[str]) -> str:
    parser = _MarkdownSanitizer(open_tags, asset_token)
    parser.feed(raw_html)
    # An unterminated tag at the end stays visible as text instead of vanishing.
    tail, parser.rawdata = parser.rawdata, ""
    if tail:
        parser.handle_data(tail)
    parser.close()
    return "".join(parser.out)


def _closing_tags(tags: list[str]) -> str:
    return "".join(f"</{t}>" for t in reversed(tags))


def _anchor_lines(body: str, first: int) -> str:
    """Wrap each rendered line in a span carrying its source line, for line_sync.

    Line breaks stay outside the spans, so layout and copied text are unchanged.
    """
    if not body:
        return body
    return "\n".join(
        f'<span class="ln" data-l="{first + k}">{line}</span>'
        for k, line in enumerate(body.split("\n"))
    )


def _anchor(base: int | None, start: int, end: int | None = None) -> str:
    """line_sync attributes for a block covering 0-based source lines [start, end)."""
    if base is None:
        return ""
    first = base + start + 1
    last = base + (start + 1 if end is None else end)
    return f' data-l="{first}"' + (f' data-e="{last}"' if last > first else "")


def highlight_code(
    code: str, language: str = "python", first_line: int | None = None, *, tokens: bool = False
) -> str:
    """Highlight code with pygments if installed, else escaped <pre><code>.

    With `first_line` every rendered line is anchored to its source line.
    tokens adds the finer classes a theme from the editor colors (_tag_tokens).
    """
    if not HAS_PYGMENTS:
        body = html.escape(code)
        if first_line is not None:
            body = _anchor_lines(body, first_line)
        return f'<pre class="codehilite"><code>{body}</code></pre>'
    try:
        lexer = _pyg_get_lexer(language) if language else _PygTextLexer()
    except Exception:
        lexer = _PygTextLexer()
    highlighted = _pyg_highlight(code, lexer, _PygHtmlFormatter(nowrap=True)).rstrip("\n")
    if tokens:
        highlighted = _tag_tokens(highlighted)
    if first_line is not None:
        # pygments drops leading blank lines, so the first rendered line sits lower
        skipped = len(code) - len(code.lstrip("\n"))
        highlighted = _anchor_lines(highlighted, first_line + skipped)
    return f'<pre class="codehilite"><code>{highlighted}</code></pre>'


_SPAN_RE = re.compile(r'<span class="([^"]+)">([^<]*)</span>|[^<]+')
_BRACKET_RUN_RE = re.compile(r"[()\[\]{}]+|[^()\[\]{}]+")
# keywords pygments lumps under k that treesitter captures apart, by palette key
_KEYWORD_KEYS = {
    **dict.fromkeys(("def", "lambda"), "kfn"),
    "class": "kty",
    **dict.fromkeys(("return", "yield"), "kre"),
    **dict.fromkeys(("if", "elif", "else"), "kif"),
    **dict.fromkeys(("for", "while", "break", "continue"), "klo"),
    **dict.fromkeys(("try", "except", "finally", "raise"), "kex"),
    **dict.fromkeys(("async", "await"), "kco"),
}
_NAME_CLASSES = ("n", "n no", "n ty")
_CALLEE_CLASSES = frozenset((*_NAME_CLASSES, "nb", "bp", "nc", "nd", "fm", "n fc", "n ct"))
# the naming conventions treesitter highlights as @constant and @type
_CONSTANT_NAME_RE = re.compile(r"[A-Z][A-Z_0-9]*")
_TYPE_NAME_RE = re.compile(r"[A-Z].*[a-z]")


def _tag_tokens(highlighted: str) -> str:
    """Retag pygments spans where editor colorschemes are finer grained:
    brackets, calls and constructors, parameters, `.`, None and keyword kinds."""
    matches = list(_SPAN_RE.finditer(highlighted))
    if sum(len(m.group(0)) for m in matches) != len(highlighted):
        return highlighted
    toks: list[list[str]] = []  # [classes, text], classes "" for bare text
    for m in matches:
        if m.group(1) == "p":
            runs = _BRACKET_RUN_RE.findall(m.group(2))
            toks += [["p pb" if run[0] in "()[]{}" else "p", run] for run in runs]
        elif m.group(1):
            toks.append([m.group(1), m.group(2)])
        else:
            toks.append(["", m.group(0)])

    frames: list[str] = []  # per open bracket: "def", "call" or ""
    seen: list[int] = []  # indexes of the tokens that are not whitespace
    pending_def = importing = False
    lambda_depth: int | None = None
    for i, tok in enumerate(toks):
        cls, text = tok
        if "\n" in text:
            importing = False
        if not text.strip():
            continue
        prev = toks[seen[-1]] if seen else ["", ""]
        before = toks[seen[-2]][1] if len(seen) > 1 else ""
        in_params = bool(frames) and frames[-1] == "def" or lambda_depth == len(frames)
        if cls == "n" and in_params and prev[1] in ("(", ",", "*", "**", "lambda"):
            tok[0] = "n pa"
        elif cls == "n" and _CONSTANT_NAME_RE.fullmatch(text):
            tok[0] = "n no"
        elif cls == "n" and _TYPE_NAME_RE.match(text):
            tok[0] = "n ty"
        elif cls == "o" and text == ".":
            tok[0] = "p"
        elif cls == "o" and text.startswith("=") and not text.startswith("=="):
            if frames and frames[-1] == "call" and prev[0] == "n" and before[-1:] in ("(", ","):
                prev[0] = "n pa"
        elif cls == "kc" and text == "None":
            tok[0] = "kc cb"
        elif cls == "kn":
            importing = True
        elif cls == "k":
            pending_def = pending_def or text == "def"
            if text == "lambda":
                lambda_depth = len(frames)
            if text == "as" and importing:
                tok[0] = "k kn"
            elif text in _KEYWORD_KEYS:
                tok[0] = f"k {_KEYWORD_KEYS[text]}"
        elif cls == "fm" and pending_def and text in ("__init__", "__new__"):
            tok[0] = "fm ct"
        elif cls == "p" and text == ":" and lambda_depth == len(frames):
            lambda_depth = None
        elif cls == "p pb":
            for j, char in enumerate(text):
                if char in "([{":
                    if j == 0 and toks[i - 1] is prev and prev[0] in _NAME_CLASSES and char == "(":
                        prev[0] = "n ct" if prev[1][:1].isupper() else "n fc"
                    if j:
                        callee = text[j - 1] in ")]"
                    else:
                        callee = toks[i - 1] is prev and (
                            prev[0] in _CALLEE_CLASSES or prev[1][-1:] in ")]"
                        )
                    if char == "(":
                        frames.append("def" if pending_def else "call" if callee else "")
                    else:
                        frames.append("")
                    pending_def = False
                elif frames:
                    frames.pop()
        seen.append(i)
    return "".join(f'<span class="{cls}">{text}</span>' if cls else text for cls, text in toks)


# palette key -> pygments classes it colors, and the key it falls back to
_TOKEN_CLASSES: tuple[tuple[str, str, str | None], ...] = (
    ("k", "k kd kr kp", None),
    ("kn", "kn", "k"),
    ("ow", "ow", "k"),
    ("kc", "kc", None),
    ("kt", "kt", None),
    ("s", "s s1 s2 sa sb sc dl sh sx ss", None),
    ("sd", "sd", "s"),
    ("sr", "sr", "s"),
    ("se", "se", None),
    ("si", "si", None),
    ("c", "c c1 cm ch cs cp cpf", None),
    ("m", "m mi mh mo mb il", None),
    ("mf", "mf", "m"),
    ("nf", "nf fm", None),
    ("nc", "nc", "nf"),
    ("nb", "nb", None),
    ("bp", "bp", "nb"),
    ("ne", "ne", None),
    ("nn", "nn", None),
    ("nd", "nd", None),
    ("vm", "vm", None),
    ("n", "n", None),
    ("fc", "fc", None),
    ("o", "o", None),
    ("p", "p", None),
    ("pb", "pb", "p"),
    ("pa", "pa", "n"),
    ("ct", "ct", "fc"),
    ("cb", "cb", "kc"),
    ("kfn", "kfn", "k"),
    ("kty", "kty", "k"),
    ("kre", "kre", "k"),
    ("kif", "kif", "k"),
    ("klo", "klo", "k"),
    ("kex", "kex", "k"),
    ("kco", "kco", "k"),
    ("no", "no", "n"),
    ("ty", "ty", "n"),
)


def pygments_css() -> str:
    if not HAS_PYGMENTS:
        return ""
    return (
        ".codehilite .k,.codehilite .kn,.codehilite .kd,.codehilite .ow{color:#cf222e}"
        ".codehilite .s,.codehilite .s1,.codehilite .s2,.codehilite .sa,"
        ".codehilite .sb,.codehilite .sd{color:#0a3069}"
        ".codehilite .c,.codehilite .c1,.codehilite .cm{color:var(--muted);font-style:italic}"
        ".codehilite .mi,.codehilite .mf,.codehilite .mh,.codehilite .mo{color:#0550ae}"
        ".codehilite .nf,.codehilite .nc{color:#8250df}"
        ".codehilite .nb,.codehilite .bp{color:#953800}"
        "@media(prefers-color-scheme:dark){"
        ".codehilite .k,.codehilite .kn,.codehilite .kd,.codehilite .ow{color:#ff7b72}"
        ".codehilite .s,.codehilite .s1,.codehilite .s2,.codehilite .sa,"
        ".codehilite .sb,.codehilite .sd{color:#a5d6ff}"
        ".codehilite .mi,.codehilite .mf,.codehilite .mh,.codehilite .mo{color:#79c0ff}"
        ".codehilite .nf,.codehilite .nc{color:#d2a8ff}"
        ".codehilite .nb,.codehilite .bp{color:#ffa657}}"
    )


_HEX_COLOR_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
_THEME_BASE: dict[str, dict[str, str]] = {
    "light": {
        "bg": "#ffffff", "fg": "#1f2328", "surface": "#f6f8fa", "accent": "#0969da",
        "ok": "#1a7f37", "warn": "#9a6700", "err": "#cf222e",
    },
    "dark": {
        "bg": "#0d1117", "fg": "#e6edf3", "surface": "#161b22", "accent": "#58a6ff",
        "ok": "#3fb950", "warn": "#d29922", "err": "#f85149",
    },
}
# page variable -> palette key and the value used when the palette lacks it
_THEME_DERIVED: tuple[tuple[str, str, str], ...] = (
    ("code-bg", "code_bg", "var(--surface)"),
    ("border", "border", "color-mix(in srgb,var(--fg) 18%,var(--bg))"),
    ("muted", "muted", "color-mix(in srgb,var(--fg) 62%,var(--bg))"),
    ("link", "link", "var(--accent)"),
    ("active-bd", "active", "var(--accent)"),
    ("stale-bd", "stale", "var(--warn)"),
    ("stale-bg", "stale_bg", "color-mix(in srgb,var(--stale-bd) 14%,var(--bg))"),
)
_HEADINGS = ("h1", "h2", "h3", "h4", "h5", "h6")


def _token_css(colors: dict[str, str], italic: set[str], bold: set[str]) -> str:
    # a class the palette leaves out looks like its parent
    looks: dict[str, tuple[str, bool, bool]] = {}
    rules: list[str] = []

    def rule(selector: str, look: tuple[str, bool, bool]) -> None:
        color, is_italic, is_bold = look
        rules.append(
            f"{selector}{{color:{color};font-style:{'italic' if is_italic else 'normal'};"
            f"font-weight:{700 if is_bold else 'inherit'}}}"
        )

    for key, classes, parent in _TOKEN_CLASSES:
        if key in colors or parent is None:
            looks[key] = (colors.get(key, "inherit"), key in italic, key in bold)
        else:
            looks[key] = looks[parent]
        rule(",".join(f".codehilite .{cls}" for cls in classes.split()), looks[key])
    # a constructor def keeps the function color when nothing sets a constructor one
    if "ct" not in colors:
        rule(".codehilite .fm.ct", looks["nf"])
    return "".join(rules)


def theme_css(theme: Any) -> str:
    """CSS for an editor palette: {"mode": "dark" | "light",
    "colors": {key: "#rrggbb"}, "italic": [keys], "bold": [keys]}.

    Returns "" (the page's own light/dark scheme) for anything else.
    Only #rrggbb values pass, so a palette cannot inject CSS.
    """
    if not isinstance(theme, dict) or theme.get("mode") not in _THEME_BASE:
        return ""
    mode = theme["mode"]
    raw = theme.get("colors")
    colors = {
        key: value.lower()
        for key, value in (raw.items() if isinstance(raw, dict) else ())
        if isinstance(key, str) and isinstance(value, str) and _HEX_COLOR_RE.match(value)
    }

    def keys(field: str) -> set[str]:
        val = theme.get(field)
        return {k for k in val if isinstance(k, str)} if isinstance(val, list) else set()

    decls = [f"color-scheme:{mode}"]
    decls += [f"--{name}:{colors.get(name, base)}" for name, base in _THEME_BASE[mode].items()]
    decls += [f"--{name}:{colors.get(key, default)}" for name, key, default in _THEME_DERIVED]
    decls.append("scrollbar-color:var(--border) var(--bg)")
    rules = [":root{" + ";".join(decls) + "}", "a{color:var(--link)}"]
    rules.append("table,th,td{border-color:var(--border)}")
    rules += [f"{key}{{color:{colors[key]}}}" for key in _HEADINGS if key in colors]
    if "raw" in colors:
        rules.append(f"p code,li code,td code{{color:{colors['raw']}}}")
    return "".join(rules) + _token_css(colors, keys("italic"), keys("bold"))


def theme_style(css: str) -> str:
    # sits in main#notebook, so the page's full re-render repaints it
    return f"<style>{css}</style>" if css else ""


def render_math(tex: str, display: bool = False) -> str:
    """Render LaTeX math via latex2mathml if available, else styled TeX fallback."""
    cleaned = tex.strip()
    tag = "div" if display else "span"
    cls = "math-block" if display else "math"
    if HAS_LATEX2MATHML:
        try:
            mode = "block" if display else "inline"
            return f'<{tag} class="{cls}">{_latex2mathml.convert(cleaned, display=mode)}</{tag}>'
        except Exception:
            pass
    return f'<{tag} class="{cls}">{html.escape(cleaned)}</{tag}>'


def _rewrite_asset_url(url: str, token: str, *, export: bool = False) -> str:
    u = url.strip()
    if export or not u or u.startswith(("http://", "https://", "data:", "/", "#")):
        return u
    encoded = urllib.parse.quote(u, safe="/")
    if token:
        return f"/asset?path={encoded}&token={urllib.parse.quote(token, safe='')}"
    return f"/asset?path={encoded}"


def _render_inline(
    text: str, token: str = "", *, export: bool = False, raw_html: bool = False
) -> str:
    if raw_html:
        return _render_inline_html(text, token, export=export)
    placeholders: list[str] = []

    def stash(fragment: str) -> str:
        key = f"\x00PH{len(placeholders)}\x00"
        placeholders.append(fragment)
        return key

    s = re.sub(r"`([^`\n]+)`", lambda m: stash(f"<code>{html.escape(m.group(1))}</code>"), text)
    s = re.sub(
        r"(?<!\$)\$(?!\$)(?!\s)([^$\n]+?)(?<!\s)\$(?!\$)",
        lambda m: stash(render_math(m.group(1), display=False)),
        s,
    )

    def repl_img(match: re.Match[str]) -> str:
        alt = html.escape(match.group(1), quote=True)
        raw_url = match.group(2).strip()
        if not _is_safe_url(raw_url, allow_data_image=True):
            return stash(alt)
        url = _rewrite_asset_url(raw_url, token, export=export)
        return stash(f'<img src="{html.escape(url, quote=True)}" alt="{alt}">')

    def repl_link(match: re.Match[str]) -> str:
        label = html.escape(match.group(1))
        raw_url = match.group(2).strip()
        if not _is_safe_url(raw_url, allow_data_image=False):
            return stash(label)
        safe_href = html.escape(raw_url, quote=True)
        return stash(f'<a href="{safe_href}" target="_blank" rel="noopener">{label}</a>')

    s = re.sub(r"!\[([^\]]*)\]\(([^)]+)\)", repl_img, s)
    s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", repl_link, s)
    s = _render_emphasis(html.escape(s))

    for idx, frag in enumerate(placeholders):
        s = s.replace(f"\x00PH{idx}\x00", frag)
    return s


def _render_emphasis(s: str) -> str:
    s = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"__(.+?)__", r"<strong>\1</strong>", s)
    s = re.sub(r"~~(.+?)~~", r"<del>\1</del>", s)
    s = re.sub(r"(?<!\*)\*(?!\*)(.+?)(?<!\*)\*(?!\*)", r"<em>\1</em>", s)
    return re.sub(r"(?<!\w)_([^_]+)_(?!\w)", r"<em>\1</em>", s)


_INLINE_TAGS: frozenset[str] = frozenset(
    {
        "a", "b", "br", "code", "em", "i", "img", "kbd", "mark", "s", "small", "span",
        "strong", "sub", "sup", "u",
    }
)
_HTML_ATTR = r"""\s+[A-Za-z_:][\w.:-]*(?:\s*=\s*(?:[^\s"'=<>`]+|'[^']*'|"[^"]*"))?"""
_HTML_TAG_RE = re.compile(
    rf"<[A-Za-z][A-Za-z0-9-]*(?:{_HTML_ATTR})*\s*/?>|</[A-Za-z][A-Za-z0-9-]*\s*>"
)
_HTML_TAG_NAME_RE = re.compile(r"</?([A-Za-z][A-Za-z0-9-]*)")
_PLACEHOLDER_RE = re.compile(r"\x00PH(\d+)\x00")


def _render_inline_html(text: str, token: str = "", *, export: bool = False) -> str:
    """_render_inline that also renders allowlisted inline HTML tags.

    Tags are balanced within the paragraph, and link and image attributes get
    the text as written, never a rendered tag.
    """
    # A fragment is finished HTML, or (name, open tag) / (name, None) for an
    # inline tag that is balanced only once it is known to be rendered.
    fragments: list[str | tuple[str, str | None]] = []
    sources: list[str] = []
    open_tags: list[str] = []
    asset_token = None if export else token

    def stash(fragment: str | tuple[str, str | None], source: str) -> str:
        fragments.append(fragment)
        sources.append(source)
        return f"\x00PH{len(fragments) - 1}\x00"

    def as_source(s: str) -> str:
        return _PLACEHOLDER_RE.sub(lambda m: as_source(sources[int(m.group(1))]), s)

    def emit(fragment: str | tuple[str, str | None]) -> str:
        if isinstance(fragment, str):
            return expand(fragment)
        name, tag = fragment
        if tag is not None:
            open_tags.append(name)
            return tag
        if name not in open_tags:
            return ""
        closed: list[str] = []
        while not closed or closed[-1] != name:
            closed.append(open_tags.pop())
        return "".join(f"</{t}>" for t in closed)

    def expand(s: str) -> str:
        return _PLACEHOLDER_RE.sub(lambda m: emit(fragments[int(m.group(1))]), s)

    s = re.sub(
        r"`([^`\n]+)`",
        lambda m: stash(f"<code>{html.escape(m.group(1))}</code>", m.group(0)),
        text.replace("\x00", "\ufffd"),
    )
    s = re.sub(
        r"(?<!\$)\$(?!\$)(?!\s)([^$\n]+?)(?<!\s)\$(?!\$)",
        lambda m: stash(render_math(as_source(m.group(1)), display=False), m.group(0)),
        s,
    )

    def repl_tag(match: re.Match[str]) -> str:
        raw = match.group(0)
        name = _HTML_TAG_NAME_RE.match(raw).group(1).lower()
        if name not in _INLINE_TAGS:
            return raw
        if raw.startswith("</"):
            return stash((name, None), raw)
        tag = _sanitize_markdown_html(as_source(raw), asset_token, [])
        if name in _VOID_TAGS or raw.endswith("/>"):
            return stash(tag, raw)
        return stash((name, tag), raw)

    def repl_img(match: re.Match[str]) -> str:
        alt = html.escape(as_source(match.group(1)), quote=True)
        raw_url = as_source(match.group(2)).strip()
        if not _is_safe_url(raw_url, allow_data_image=True):
            return stash(alt, match.group(0))
        url = _rewrite_asset_url(raw_url, token, export=export)
        return stash(f'<img src="{html.escape(url, quote=True)}" alt="{alt}">', match.group(0))

    def repl_link(match: re.Match[str]) -> str:
        label = html.escape(match.group(1))
        raw_url = as_source(match.group(2)).strip()
        if not _is_safe_url(raw_url, allow_data_image=False):
            return stash(label, match.group(0))
        href = html.escape(_namespace_attr("href", raw_url), quote=True)
        target = "" if raw_url.startswith("#") else ' target="_blank" rel="noopener"'
        return stash(f'<a href="{href}"{target}>{label}</a>', match.group(0))

    s = _HTML_TAG_RE.sub(repl_tag, s)
    s = re.sub(r"!\[([^\]]*)\]\(([^)]+)\)", repl_img, s)
    s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", repl_link, s)
    s = _render_emphasis(html.escape(s))
    return expand(s) + _closing_tags(open_tags)


_TABLE_SEP_RE = re.compile(r"^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$")
_FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})\s*([A-Za-z0-9_+-]*)\s*$")
_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
_HR_RE = re.compile(r"^\s*([-*_])(?:\s*\1){2,}\s*$")
_UL_RE = re.compile(r"^\s*[-*+]\s+")
_OL_RE = re.compile(r"^\s*\d+\.\s+")
# CommonMark HTML blocks 1-5: raw until the end marker, blank lines included.
_HTML_RAW_BLOCKS: tuple[tuple[re.Pattern[str], re.Pattern[str]], ...] = (
    (
        re.compile(r"<(?:pre|script|style|textarea)(?:\s|>|$)", re.IGNORECASE),
        re.compile(r"</(?:pre|script|style|textarea)>", re.IGNORECASE),
    ),
    (re.compile(r"<!--"), re.compile(r"-->")),
    (re.compile(r"<\?"), re.compile(r"\?>")),
    (re.compile(r"<![A-Za-z]"), re.compile(r">")),
    (re.compile(r"<!\[CDATA\["), re.compile(r"\]\]>")),
)
_HTML_BLOCK_START_RE = re.compile(r"</?([A-Za-z][A-Za-z0-9]*)(?:\s|/?>|$)")
# CommonMark HTML block type 6: these may interrupt a paragraph.
_HTML_BLOCK_TAGS: frozenset[str] = frozenset(
    {
        "address", "article", "aside", "base", "basefont", "blockquote", "body",
        "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div",
        "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "frame",
        "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html",
        "iframe", "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes",
        "ol", "optgroup", "option", "p", "param", "search", "section", "summary",
        "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul",
    }
)


def _html_block_start(line: str) -> tuple[int, re.Pattern[str] | None] | None:
    """CommonMark HTML block start as (type, end marker), or None.

    Type 7 (a line holding one complete tag) only counts for tags the
    sanitizer knows, so unknown tags such as <Tab> stay text. Indentation is
    ignored since there are no indented code blocks here; notebooks often
    indent raw HTML.
    """
    s = line.lstrip()
    if not s.startswith("<"):
        return None
    for kind, (start, end) in enumerate(_HTML_RAW_BLOCKS, 1):
        if start.match(s):
            return kind, end
    match = _HTML_BLOCK_START_RE.match(s)
    if match and match.group(1).lower() in _HTML_BLOCK_TAGS:
        return 6, None
    match = _HTML_TAG_RE.match(s)
    if match and not s[match.end() :].strip():
        name = _HTML_TAG_NAME_RE.match(s).group(1).lower()
        if name in _ALLOWED_TAGS or name in _DROP_CONTENT_TAGS:
            return 7, None
    return None


def _consume_html_block(
    lines: list[str], i: int, end: re.Pattern[str] | None
) -> tuple[str, int]:
    block: list[str] = []
    if end is None:
        while i < len(lines) and lines[i].strip():
            block.append(lines[i])
            i += 1
        return "\n".join(block), i
    while i < len(lines):
        block.append(lines[i])
        i += 1
        if end.search(block[-1]):
            break
    return "\n".join(block), i


def _split_table_row(line: str) -> list[str]:
    stripped = line.strip().removeprefix("|").removesuffix("|")
    return [cell.strip() for cell in stripped.split("|")]


def _consume_fence(
    lines: list[str], i: int, match: re.Match[str], base: int | None = None
) -> tuple[str, int]:
    fence_char = match.group(1)[0]
    fence_len = len(match.group(1))
    lang = match.group(2)
    close_re = re.compile(rf"^\s*{re.escape(fence_char)}{{{fence_len},}}\s*$")
    code_lines: list[str] = []
    first = None if base is None else base + i + 2
    i += 1
    while i < len(lines) and not close_re.match(lines[i]):
        code_lines.append(lines[i])
        i += 1
    if i < len(lines):
        i += 1
    return highlight_code("\n".join(code_lines), lang or "text", first), i


def _consume_math_block(lines: list[str], i: int) -> tuple[str, int]:
    stripped = lines[i].strip()
    if stripped.endswith("$$") and len(stripped) > 4:
        return render_math(stripped[2:-2], display=True), i + 1
    math_lines = [stripped[2:]]
    i += 1
    while i < len(lines) and not lines[i].strip().endswith("$$"):
        math_lines.append(lines[i])
        i += 1
    if i < len(lines):
        tail = lines[i].strip()[:-2]
        if tail:
            math_lines.append(tail)
        i += 1
    return render_math("\n".join(math_lines), display=True), i


def _consume_table(
    lines: list[str],
    i: int,
    token: str,
    *,
    export: bool,
    raw_html: bool,
    base: int | None = None,
) -> tuple[str, int]:
    headers = _split_table_row(lines[i])
    start = i
    i += 2
    rows: list[list[str]] = []
    while i < len(lines) and "|" in lines[i] and lines[i].strip():
        rows.append(_split_table_row(lines[i]))
        i += 1
    th = "".join(
        f"<th>{_render_inline(h, token, export=export, raw_html=raw_html)}</th>" for h in headers
    )
    body = "".join(
        f"<tr{_anchor(base, start + 2 + k)}>"
        + "".join(
            f"<td>{_render_inline(c, token, export=export, raw_html=raw_html)}</td>" for c in r
        )
        + "</tr>"
        for k, r in enumerate(rows)
    )
    html_tbl = (
        f'<div class="table-scroll"><table><thead><tr{_anchor(base, start)}>{th}</tr></thead>'
        f"<tbody>{body}</tbody></table></div>"
    )
    return html_tbl, i


def _consume_list(
    lines: list[str],
    i: int,
    pat: re.Pattern[str],
    tag: str,
    token: str,
    *,
    export: bool,
    raw_html: bool,
    base: int | None = None,
) -> tuple[str, int]:
    items: list[str] = []
    start = i
    while i < len(lines) and pat.match(lines[i]):
        items.append(pat.sub("", lines[i]))
        i += 1
    li_html = "".join(
        f"<li{_anchor(base, start + k)}>"
        f"{_render_inline(it, token, export=export, raw_html=raw_html)}</li>"
        for k, it in enumerate(items)
    )
    return f"<{tag}>{li_html}</{tag}>", i


def _starts_block(lines: list[str], i: int, raw_html: bool) -> bool:
    line = lines[i]
    if not line.strip():
        return True
    if (
        _FENCE_RE.match(line)
        or line.strip().startswith("$$")
        or _HEADING_RE.match(line)
        or re.match(r"^\s*>", line)
        or _UL_RE.match(line)
        or _OL_RE.match(line)
    ):
        return True
    if raw_html:
        html_start = _html_block_start(line)
        if html_start and html_start[0] != 7:
            return True
    return "|" in line and i + 1 < len(lines) and bool(_TABLE_SEP_RE.match(lines[i + 1]))


def render_markdown(
    text: str,
    token: str = "",
    *,
    export: bool = False,
    raw_html: bool = False,
    line_base: int | None = None,
) -> str:
    """Clean pure-Python Markdown renderer (headings, fences, lists, tables, math).

    With raw_html, HTML blocks and inline tags go through the allowlist sanitizer.
    With `line_base` (source line offset of `text`) blocks carry line_sync anchors.
    """
    lines = text.replace("\r\n", "\n").split("\n")
    n = len(lines)
    i = 0
    out: list[str] = []
    open_tags: list[str] = []

    while i < n:
        line = lines[i]
        stripped = line.strip()
        if not stripped:
            i += 1
            continue
        fence_m = _FENCE_RE.match(line)
        if fence_m:
            frag, i = _consume_fence(lines, i, fence_m, line_base)
            out.append(frag)
            continue
        if stripped.startswith("$$"):
            start = i
            frag, i = _consume_math_block(lines, i)
            if line_base is not None:
                frag = f"<div{_anchor(line_base, start, i)}>{frag}</div>"
            out.append(frag)
            continue
        html_start = _html_block_start(line) if raw_html else None
        if html_start:
            block, i = _consume_html_block(lines, i, html_start[1])
            out.append(_sanitize_markdown_html(block, None if export else token, open_tags))
            continue
        head_m = _HEADING_RE.match(line)
        if head_m:
            lvl = len(head_m.group(1))
            heading = _render_inline(head_m.group(2), token, export=export, raw_html=raw_html)
            out.append(f"<h{lvl}{_anchor(line_base, i)}>{heading}</h{lvl}>")
            i += 1
            continue
        if _HR_RE.match(line):
            out.append(f"<hr{_anchor(line_base, i)}>")
            i += 1
            continue
        if re.match(r"^\s*>", line):
            bq: list[str] = []
            inner_base = None if line_base is None else line_base + i
            while i < n and re.match(r"^\s*>", lines[i]):
                bq.append(re.sub(r"^\s*>\s?", "", lines[i]))
                i += 1
            inner = render_markdown(
                "\n".join(bq), token, export=export, raw_html=raw_html, line_base=inner_base
            )
            out.append(f"<blockquote>{inner}</blockquote>")
            continue
        if "|" in line and i + 1 < n and _TABLE_SEP_RE.match(lines[i + 1]):
            frag, i = _consume_table(
                lines, i, token, export=export, raw_html=raw_html, base=line_base
            )
            out.append(frag)
            continue
        if _UL_RE.match(line):
            frag, i = _consume_list(
                lines, i, _UL_RE, "ul", token, export=export, raw_html=raw_html, base=line_base
            )
            out.append(frag)
            continue
        if _OL_RE.match(line):
            frag, i = _consume_list(
                lines, i, _OL_RE, "ol", token, export=export, raw_html=raw_html, base=line_base
            )
            out.append(frag)
            continue

        para = [line]
        start = i
        i += 1
        while i < n and not _starts_block(lines, i, raw_html):
            para.append(lines[i])
            i += 1
        para_html = _render_inline(chr(10).join(para), token, export=export, raw_html=raw_html)
        out.append(f"<p{_anchor(line_base, start, i)}>{para_html}</p>")

    if open_tags:
        out.append(_closing_tags(open_tags))
    return "\n".join(out)


_TB_CELL_RE = re.compile(r"Cell\s+In\[(\d+)\],\s*line\s+(\d+)")
_TB_FILE_RE = re.compile(r'File\s+"([^"]+)",\s*line\s+(\d+)')


def render_traceback(text: str, own_index: int | None = None) -> str:
    """Render Python/IPython traceback with clickable jump buttons for frames."""
    lines = apply_carriage_returns(text).split("\n")
    rendered: list[str] = []
    own_attr = f' data-own-index="{own_index}"' if own_index is not None else ""

    for line in lines:
        plain = strip_ansi(line)
        line_html = ansi_to_html(line)
        cm = _TB_CELL_RE.search(plain)
        if cm:
            ec, ln = cm.group(1), cm.group(2)
            rendered.append(
                f'<button type="button" class="tb-jump" data-kind="cell" '
                f'data-exec-count="{ec}" data-line="{ln}"{own_attr}>{line_html}</button>'
            )
            continue
        fm = _TB_FILE_RE.search(plain)
        if fm:
            fpath = html.escape(fm.group(1), quote=True)
            ln = fm.group(2)
            rendered.append(
                f'<button type="button" class="tb-jump" data-kind="file" '
                f'data-path="{fpath}" data-line="{ln}">{line_html}</button>'
            )
            continue
        rendered.append(line_html)

    joined = "\n".join(rendered)
    return f'<pre class="output error">{joined}</pre>'


def _wrap_tables(safe_html: str) -> str:
    if "<table" not in safe_html.lower():
        return safe_html
    return re.sub(
        r"(<table\b.*?</table>)",
        r'<div class="table-scroll">\1</div>',
        safe_html,
        flags=re.IGNORECASE | re.DOTALL,
    )


def _join_text(val: Any) -> str:
    if isinstance(val, list):
        return "".join(str(x) for x in val)
    return str(val or "")


def _render_image_link(mime: str, raw_b64: str, alt: str) -> str:
    """Validate and escape base64 data URI before rendering clickable <a><img>."""
    cleaned = re.sub(r"\s+", "", raw_b64)
    if not cleaned or not _BASE64_RE.match(cleaned):
        return '<pre class="output error">Invalid base64 image data</pre>'
    src = html.escape(f"data:{mime};base64,{cleaned}", quote=True)
    safe_alt = html.escape(alt, quote=True)
    return (
        f'<a class="output img-link" href="{src}" target="_blank">'
        f'<img src="{src}" alt="{safe_alt}"></a>'
    )


def _render_rich_data(
    data: dict[str, Any],
    token: str,
    *,
    export: bool,
    frames: str = "",
    own_port: int = 0,
    frame_key: str = "",
) -> str:
    if "image/png" in data:
        return _render_image_link("image/png", _join_text(data["image/png"]), "plot")
    if "image/jpeg" in data:
        return _render_image_link("image/jpeg", _join_text(data["image/jpeg"]), "image")
    if "image/svg+xml" in data:
        b64 = base64.b64encode(_join_text(data["image/svg+xml"]).encode("utf-8")).decode("ascii")
        return _render_image_link("image/svg+xml", b64, "svg")
    if "text/html" in data:
        raw = _join_text(data["text/html"])
        safe = _wrap_tables(
            sanitize_html(raw, frames=frames, own_port=own_port, frame_key=frame_key)
        )
        return f'<div class="output rich-html">{safe}</div>'
    if "text/markdown" in data:
        md_html = render_markdown(_join_text(data["text/markdown"]), token, export=export)
        return f'<div class="output rich-md">{md_html}</div>'
    if "text/latex" in data:
        math_html = render_math(_join_text(data["text/latex"]), display=True)
        return f'<div class="output rich-math">{math_html}</div>'
    if "text/plain" in data:
        text = apply_carriage_returns(_join_text(data["text/plain"]))
        return f'<pre class="output plain">{ansi_to_html(text)}</pre>'
    return ""


def render_output(
    output: dict[str, Any],
    own_index: int,
    token: str = "",
    *,
    export: bool = False,
    frames: str = "",
    own_port: int = 0,
    frame_key: str = "",
) -> str:
    if not isinstance(output, dict):
        return ""
    otype = output.get("output_type", "")
    if otype == "stream":
        name = output.get("name", "stdout")
        name = name if name in ("stdout", "stderr") else "stdout"
        text = apply_carriage_returns(_join_text(output.get("text", "")))
        return f'<pre class="output stream stream-{name}">{ansi_to_html(text)}</pre>'
    if otype == "error":
        tb = output.get("traceback")
        fallback = f"{output.get('ename', 'Error')}: {output.get('evalue', '')}"
        raw = "\n".join(str(x) for x in tb) if tb else fallback
        return render_traceback(raw, own_index=own_index)
    if otype in ("execute_result", "display_data"):
        data = output.get("data")
        if not isinstance(data, dict):
            return ""
        return _render_rich_data(
            data, token, export=export, frames=frames, own_port=own_port, frame_key=frame_key
        )
    return ""


def _render_code_header(
    idx: int, cell: dict[str, Any], stale_info: dict[str, Any] | None, *, export: bool
) -> str:
    status = cell.get("status", "idle")
    has_error = bool(cell.get("has_error", False))
    ec = cell.get("execution_count")
    ec_label = f"[{ec}]" if ec is not None else "[ ]"
    badge = ""
    if status == "busy":
        badge = '<span class="badge badge-busy">● running</span>'
    elif has_error:
        badge = '<span class="badge badge-err">✗ error</span>'
    elif stale_info:
        reason_str = dag.format_stale_reasons(stale_info)
        label = f"⚠ stale ({reason_str})" if reason_str else "⚠ stale"
        badge = f'<span class="badge badge-stale">{html.escape(label)}</span>'
    elif ec is not None:
        badge = '<span class="badge badge-ok">✓</span>'

    dur_ms = cell.get("duration_ms")
    dur = f"<span>{dur_ms / 1000:.1f}s</span>" if isinstance(dur_ms, (int, float)) else ""
    interrupt = (
        '<button type="button" class="interrupt-btn" title="Interrupt kernel">■</button>'
        if status == "busy" and not export
        else ""
    )
    return (
        f'<div class="cell-header"><span>#{idx + 1}</span><span>{ec_label}</span>'
        f"{badge}{dur}{interrupt}</div>"
    )


def render_cell_html(
    cell: dict[str, Any],
    stale_info: dict[str, Any] | None = None,
    *,
    token: str = "",
    report: bool = False,
    active: bool = False,
    export: bool = False,
    raw_html: bool = False,
    own_port: int = 0,
    app_outputs: Mapping[int, int] | None = None,
    tokens: bool = False,
    line_sync: bool = False,
) -> str:
    """Render one cell. app_outputs (preview_apps) maps id() of the outputs the
    running kernel made to a stable key: local app frames in those embed on the
    live page, and other outputs and exports link to them.
    """
    idx = int(cell.get("index", 0))
    cell_type = str(cell.get("cell_type", "code"))
    source = _join_text(cell.get("source", ""))

    classes = ["cell", f"cell-{cell_type}"]
    if active:
        classes.append("active")
    if stale_info and not report:
        classes.append("stale")
    cls_str = " ".join(classes)

    # line 0 is the cell marker, so the first source line is 1
    anchors = line_sync and not export
    if cell_type == "markdown":
        body = render_markdown(
            source, token=token, export=export, raw_html=raw_html, line_base=0 if anchors else None
        )
        return f'<section id="cell-{idx}" class="{cls_str}" data-index="{idx}">{body}</section>'
    if cell_type == "raw":
        raw = html.escape(source)
        body = f'<pre class="raw">{_anchor_lines(raw, 1) if anchors else raw}</pre>'
        return f'<section id="cell-{idx}" class="{cls_str}" data-index="{idx}">{body}</section>'

    outputs = cell.get("outputs") if isinstance(cell.get("outputs"), list) else []
    rendered_outputs = []
    for out in outputs:
        frames, key = "", ""
        if app_outputs is not None:
            live = None if export else app_outputs.get(id(out))
            frames, key = ("link", "") if live is None else ("embed", str(live))
        rendered = render_output(
            out,
            own_index=idx,
            token=token,
            export=export,
            frames=frames,
            own_port=own_port,
            frame_key=key,
        )
        if rendered:
            rendered_outputs.append(rendered)
    if report and not rendered_outputs:
        return ""

    parts: list[str] = []
    if not report:
        parts.append(_render_code_header(idx, cell, stale_info, export=export))
        code_html = highlight_code(source, "python", 1 if anchors else None, tokens=tokens)
        parts.append(f'<div class="cell-input">{code_html}</div>')
    if rendered_outputs:
        parts.append(f'<div class="cell-outputs">{"".join(rendered_outputs)}</div>')

    inner = "".join(parts)
    return f'<section id="cell-{idx}" class="{cls_str}" data-index="{idx}">{inner}</section>'


def _frames_script() -> str:
    """Keeps local app frames running while the live page re-renders around them."""
    with open(_FRAMES_JS_PATH, "r", encoding="utf-8") as fh:
        return f"<script>{fh.read()}</script>"


def render_document(
    cells: list[dict[str, Any]],
    stale_map: dict[int, dict[str, Any]] | None = None,
    title: str = "Notebook",
    *,
    report: bool = False,
    export: bool = False,
    token: str = "",
    active_index: int | None = None,
    nonce: str = "",
    raw_html: bool = False,
    own_port: int = 0,
    app_outputs: Mapping[int, int] | None = None,
    theme: str = "",
    line_sync: bool = False,
) -> str:
    """Render full standalone HTML document from page.html template.

    A nonce marks the live inline scripts for the page's Content-Security-Policy.
    theme is CSS from theme_css(); exports keep it.
    With line_sync the live page also gets sync.js and line anchors.
    """
    with open(_TEMPLATE_PATH, "r", encoding="utf-8") as fh:
        template = fh.read()

    stale_map = stale_map or {}
    cell_fragments: list[str] = []
    for idx, cell in enumerate(cells):
        c = dict(cell) if isinstance(cell, dict) else {}
        c.setdefault("index", idx)
        frag = render_cell_html(
            c,
            stale_map.get(idx),
            token=token,
            report=report,
            active=(active_index == idx),
            export=export,
            raw_html=raw_html,
            own_port=own_port,
            app_outputs=app_outputs,
            tokens=bool(theme),
            line_sync=line_sync,
        )
        if frag:
            cell_fragments.append(frag)

    if export:
        doc = re.sub(r"<!--LIVE_BAR-->.*?<!--/LIVE_BAR-->\s*", "", template, flags=re.DOTALL)
        doc = re.sub(r"<!--LIVE_SCRIPT-->.*?<!--/LIVE_SCRIPT-->\s*", "", doc, flags=re.DOTALL)
    else:
        qtok = urllib.parse.quote(token, safe="")
        frames_js = _frames_script() if app_outputs is not None else ""
        doc = template.replace("<!--LIVE_BAR-->", "").replace("<!--/LIVE_BAR-->", "")
        doc = doc.replace("<!--LIVE_SCRIPT-->", "").replace("<!--/LIVE_SCRIPT-->", frames_js)
        doc = doc.replace("{{TOKEN_URL}}", qtok)
        doc = doc.replace("{{TOKEN_JSON}}", json.dumps(token))
        sync_js = ""
        if line_sync:
            with open(_SYNC_JS_PATH, "r", encoding="utf-8") as fh:
                sync_js = f"\n<script>\n{fh.read()}</script>"
        doc = doc.replace("{{SYNC_JS}}", sync_js)
        if nonce:
            doc = doc.replace("<script>", f'<script nonce="{html.escape(nonce)}">')

    doc = doc.replace("{{TITLE}}", html.escape(title))
    doc = doc.replace("{{PYGMENTS_CSS}}", pygments_css())
    doc = doc.replace("{{CELLS}}", theme_style(theme) + "\n".join(cell_fragments))
    return doc
