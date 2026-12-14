import curses
import locale
import os
import sys
import time
import unicodedata

locale.setlocale(locale.LC_ALL, '')

# 数据目录 = 部署自己的目录 /etc/xray-deploy（cert.sh 总是显式把该目录作为 argv[1]
# 传入，两者一致）。
# 刻意【不用 /root 这类机器默认路径】，也刻意【不用脚本所在目录】：前者换台机器、
# 换个 $HOME 就报「找不到刚存下去的表」；后者在同一台机器上有两个答案 —— git 模式
# 是仓库根、curl 模式是 /etc/xray-deploy，两种启动方式会各看各的表。固定成
# /etc/xray-deploy 后两种模式同一处，且 config.txt / .config.tsv 里的 Cloudflare
# API 令牌明文完全不进 git 工作区（无 argv 直跑时尤其重要：旧兜底会把令牌写在仓库根）。
BASE_DIR = sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith("--") else "/etc/xray-deploy"
os.makedirs(BASE_DIR, exist_ok=True)
SAVE_FILE = os.path.join(BASE_DIR, "config.txt")     # 对齐版,给人看
DATA_FILE = os.path.join(BASE_DIR, ".config.tsv")    # Tab 分隔,程序读取

data = [
    ["", "vless-xhttp", "example.com", "cdn"],
    ["", "vless-grpc", "", "cdn"],
    ["", "vless-xhttp-reality", "", "直连"],
    ["", "vless-reality", "", "直连"],
    ["", "Sing-Box AnyTLS", "", "直连"],
    ["", "Hysteria2", "", "直连"],
    ["", "Naiveproxy", "", "直连"],
]
FIXED_ROWS = len(data)          # 前面这些行的协议名不可改
for _ in range(3):              # 3 行空白备用行
    data.append(["", "", "", ""])

headers = ["API 令牌", "域名协议", "域名", "模式"]
FILE_HEADERS = ["API-TOKEN", "PROTOCOL", "DOMAIN", "MODE"]
MIN_W = [10, 10, 10, 6]
MAX_W = [30, 30, 24, 8]
ROW_LINES = True


def cw(ch):
    return 2 if unicodedata.east_asian_width(ch) in "WF" else 1


def wlen(s):
    return sum(cw(ch) for ch in s)


def wrap(s, w):
    lines, cur, n = [], "", 0
    for ch in s:
        if n + cw(ch) > w:
            lines.append(cur)
            cur, n = "", 0
        cur += ch
        n += cw(ch)
    lines.append(cur)
    return lines


def tail(s, w):
    out, n = "", 0
    for ch in reversed(s):
        if n + cw(ch) > w:
            break
        out = ch + out
        n += cw(ch)
    return out


def trunc(s, w):
    if wlen(s) <= w:
        return s
    out, n = "", 0
    for ch in s:
        if n + cw(ch) > w - 1:
            break
        out += ch
        n += cw(ch)
    return out + "~"


def pad(s, w):
    return s + " " * max(0, w - wlen(s))


def center(s, w):
    total = max(0, w - wlen(s))
    left = total // 2
    return " " * left + s + " " * (total - left)


def safe_add(stdscr, y, x, text, attr=0):
    try:
        stdscr.addstr(y, x, text, attr)
    except curses.error:
        pass


LOAD_NOTE = ""

# ── 鼠标（单击选中 / 双击 = Enter，进入编辑或切换）────────────────────────
# 双击有**两条**路径，都得接住（实机 pty 探针实测出来的，不是猜的）：
#   ① 两次点击间隔在 ncurses 自己的 mouseinterval（约 166ms）**之内**：ncurses 会把
#      它们并成**一个** BUTTON1_DOUBLE_CLICKED 事件（中间的第一次单击被它吞掉），
#      自己数点击数在这里数不出来 —— 见 mouse_click 里对这个 bstate 的直接处理。
#   ② 间隔在 166ms~600ms 之间：终端给的是**两个**独立事件，ncurses 不认，只能自己
#      按时间窗判定。Python 的 curses 没暴露 curses.mouseinterval，调不了它的阈值，
#      所以慢速双击只可能靠自己这条路径兜住。
MOUSE_OK = False             # 终端不支持鼠标时保持 False，提示行也就不写「双击」那半句
MOUSE_DOUBLE_MS = 600
_last_click = (0.0, None)    # 上一次点击的 (时刻, (行,列))，只用来判双击
_last_event_t = 0.0          # 部分终端把一次物理点击报成「按下」+「抬起」两个事件，靠它并成一个
HIT_ROWS = []                # draw_table 记下的行落点 [(y, 行高, 行号)]
HIT_COLS = []                # 列落点 [(x, 列宽, 列号)]


def hit_test(my, mx):
    """屏幕坐标 → (行, 列)；落在表格外（提示行、边框、表格上下方）返回 None。"""
    r = None
    for y, h, ri in HIT_ROWS:
        if y <= my < y + h:
            r = ri
            break
    if r is None:
        return None
    for x, w, ci in HIT_COLS:
        if x <= mx < x + w + 2:      # 单元格含左右各一个空格
            return (r, ci)
    return None


def mouse_click():
    """取走一个鼠标事件，返回 ('move'|'edit', 行, 列) 或 None（事件一律取走，不能留）。"""
    global _last_click, _last_event_t
    try:
        _id, mx, my, _z, bstate = curses.getmouse()
    except curses.error:
        return None
    if not bstate & (curses.BUTTON1_CLICKED | curses.BUTTON1_PRESSED |
                     curses.BUTTON1_RELEASED | curses.BUTTON1_DOUBLE_CLICKED |
                     curses.BUTTON1_TRIPLE_CLICKED):
        return None                  # 滚轮/中键等：忽略，但事件已取走
    now = time.monotonic()
    if bstate & (curses.BUTTON1_DOUBLE_CLICKED | curses.BUTTON1_TRIPLE_CLICKED):
        # 路径①：ncurses 已替我们认定是双击（快双击），直接进编辑。
        # 放在防抖判定之前 —— 它可能就是紧跟着上一个事件来的。
        _last_event_t = now
        _last_click = (0.0, None)
        hit = hit_test(my, mx)
        return None if hit is None else ("edit",) + hit
    if now - _last_event_t < 0.05:   # 同一次点击的「按下/抬起」：并成一个
        _last_event_t = now
        return None
    _last_event_t = now
    hit = hit_test(my, mx)
    if hit is None:
        return None
    t0, rc0 = _last_click
    double = rc0 == hit and (now - t0) <= MOUSE_DOUBLE_MS / 1000.0
    _last_click = (now, hit)
    return ("edit" if double else "move",) + hit


def set_mouse(on):
    """开/关终端鼠标上报。
    关掉后鼠标就交还给终端 —— 拖选复制、右键/中键粘贴都恢复（表格里按 M 切换）。
    ⚠️ 开着的时候鼠标动作全被程序收走，终端的「右键=粘贴」会被 BUTTON3 事件顶掉，
    用户会以为粘贴坏了，所以这个开关必须在提示行里能看见。"""
    global MOUSE_OK, _last_click
    try:
        # ⚠️ Python 的 mousemask 返回的是 **元组 (availmask, oldmask)**，不是整数！
        # 写成 `mousemask(...) != 0` 会恒为真 —— 于是关掉后 MOUSE_OK 仍为 True
        # （提示行不翻、再也开不回来），终端不支持鼠标时也会谎报支持。
        r = curses.mousemask(curses.ALL_MOUSE_EVENTS if on else 0)
        avail = r[0] if isinstance(r, tuple) else r
    except curses.error:
        avail = 0
    MOUSE_OK = bool(avail)
    _last_click = (0.0, None)


def load_file():
    """启动时读取上次保存的数据"""
    global LOAD_NOTE
    if not os.path.exists(DATA_FILE):
        # 必须吵：此时表格显示的是写死在源码里的默认值（example.com），
        # 看起来跟「读到了表」一模一样，曾因此被误判成「表没存上」查错方向。
        LOAD_NOTE = f"⚠ 未找到 {DATA_FILE} — 下表是内置默认值，不是本机配置！按 S 才会写出"
        return
    try:
        with open(DATA_FILE, "r", encoding="utf-8") as f:
            lines = [ln.rstrip("\n") for ln in f]
        for i, ln in enumerate(lines[:len(data)]):
            cells = ln.split("\t")
            cells += [""] * (4 - len(cells))
            row = cells[:4]
            if i < FIXED_ROWS:
                row[1] = data[i][1]              # 固定协议名不被覆盖
            if row[3] not in ("cdn", "直连", ""):
                row[3] = data[i][3]
            data[i] = row
        LOAD_NOTE = f"数据目录 {BASE_DIR}"
    except Exception as e:
        LOAD_NOTE = f"⚠ {DATA_FILE} 解析失败({e}) — 下表是内置默认值，不是本机配置！"


def _write_atomic(path, text):
    """先写同目录 .tmp 再 os.replace：中途失败不会留下半截表。

    表是用户资产（且 --set-slot 会在脚本流程里被调用），截断式写入一旦在中途
    断掉就等于把表清空。state 文件的写入早已是这个范式（install.sh save_state）。
    """
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def save_file():
    # 1) 对齐版 config.txt(跳过全空的备用行)
    rows = [row for row in data if any(row)]
    ws = [max(len(FILE_HEADERS[c]), *(wlen(row[c]) for row in rows)) if rows
          else len(FILE_HEADERS[c]) for c in range(4)]
    txt = "  ".join(center(FILE_HEADERS[c], ws[c]) for c in range(4)).rstrip() + "\n"
    for row in rows:
        txt += "  ".join(pad(row[c], ws[c]) for c in range(4)).rstrip() + "\n"
    _write_atomic(SAVE_FILE, txt)

    # 2) 程序读取用的数据文件(保留所有行,包括空白备用行)
    _write_atomic(DATA_FILE, "".join("\t".join(row) + "\n" for row in data))


def calc_widths(screen_w):
    widths = []
    for c in range(4):
        w = max(wlen(headers[c]), *(wlen(row[c]) for row in data))
        widths.append(max(MIN_W[c], min(w, MAX_W[c])))
    while sum(widths) + 8 + 5 + 1 > screen_w:
        cand = [c for c in (0, 2) if widths[c] > 8]
        if not cand:
            break
        c = max(cand, key=lambda i: widths[i])
        widths[c] -= 1
    return widths


def draw_table(stdscr, ri, ci):
    stdscr.clear()
    sh, sw = stdscr.getmaxyx()
    widths = calc_widths(sw)
    del HIT_ROWS[:]
    del HIT_COLS[:]
    _x = 2                       # 第一列文字起点：1(左边框) + 1(边框与文字间的空格)
    for _c in range(4):          # 每列占 列宽+2(空格) 再加一根竖线
        HIT_COLS.append((_x, widths[_c], _c))
        _x += widths[_c] + 3

    heights = [max(len(wrap(row[c], widths[c])) for c in range(4)) for row in data]
    header_h = max(len(wrap(headers[c], widths[c])) for c in range(4))
    base = 1 + 1 + 1 + header_h + 1 + sum(heights) + 1 + 1 + 1
    row_lines = ROW_LINES and sh >= base + (len(data) - 1)

    def hline(y):
        safe_add(stdscr, y, 1, "+" + "+".join("-" * (w + 2) for w in widths) + "+")

    def row_block(y, cells, sel_c=None, bold=False):
        wrapped = [wrap(cells[c], widths[c]) for c in range(4)]
        h = max(len(x) for x in wrapped)
        for i in range(h):
            x = 1
            safe_add(stdscr, y + i, x, "|")
            x += 1
            for c in range(4):
                part = wrapped[c][i] if i < len(wrapped[c]) else ""
                cell = center(part, widths[c]) if bold else pad(part, widths[c])
                text = " " + cell + " "
                attr = curses.A_REVERSE if sel_c == c else (curses.A_BOLD if bold else 0)
                safe_add(stdscr, y + i, x, text, attr)
                x += widths[c] + 2
                safe_add(stdscr, y + i, x, "|")
                x += 1
        return h

    hint = ("方向键移动 | Enter 编辑/切换 | S 保存 | Q 退出 | M 开鼠标"
            if not MOUSE_OK else
            "方向键/鼠标 移动 | Enter或双击 编辑/切换 | S 保存 | Q 退出 | M 关鼠标")
    safe_add(stdscr, 0, 1, trunc(hint, sw - 2))
    # 数据目录/读取状态顶格单独一行：屏幕会被 clear()，cert.sh 在此之前打的
    # 「配置表目录: ...」日志会被抹掉，这行是唯一能当场判断读到哪去了的依据。
    note_attr = curses.A_BOLD if LOAD_NOTE.startswith("⚠") else curses.A_DIM
    safe_add(stdscr, 1, 1, trunc(LOAD_NOTE, sw - 2), note_attr)
    hline(2)
    y = 3 + row_block(3, headers, bold=True)
    hline(y)
    y += 1
    for r in range(len(data)):
        h = row_block(y, data[r], sel_c=ci if r == ri else None)
        HIT_ROWS.append((y, h, r))     # 行高随折行变化，只有这里知道落点
        y += h
        if row_lines and r < len(data) - 1:
            hline(y)
            y += 1
    hline(y)
    y += 1
    safe_add(stdscr, y, 1, trunc(f"当前 [{headers[ci]}]: {data[ri][ci]}", sw - 2))
    y += 1
    # Reality 两行的「域名」列语义（两个方向都写明，别只写一半）：
    # 表是这两个槽位 SNI 来源的唯一事实来源 —— 填域名=自有域自建（要证书），
    # 留空=借公共大站 SNI（不需要证书）。菜单 11 的逐槽提问也是改这一格。
    safe_add(stdscr, y, 1, trunc(
        "Reality 两行：填域名=自有域自建 · 留空=借公共大站 SNI", sw - 2), curses.A_DIM)
    stdscr.refresh()
    return y + 1


def input_line(stdscr, y, prompt, default=""):
    buf = list(default)
    curses.curs_set(1)
    _, sw = stdscr.getmaxyx()
    while True:
        stdscr.move(y, 0)
        stdscr.clrtoeol()
        text = "".join(buf)
        avail = max(5, sw - 3 - wlen(prompt))
        shown = tail(text, avail)
        safe_add(stdscr, y, 1, prompt + shown)
        stdscr.move(y, min(1 + wlen(prompt) + wlen(shown), sw - 1))
        stdscr.refresh()
        try:
            ch = stdscr.get_wch()
        except curses.error:
            continue
        if isinstance(ch, str):
            if ch in ("\n", "\r"):
                break
            elif ch == "\x1b":
                curses.curs_set(0)
                return None
            elif ch in ("\x7f", "\b"):
                if buf:
                    buf.pop()
            elif ch.isprintable():
                buf.append(ch)
        else:
            if ch == curses.KEY_ENTER:
                break
            elif ch == curses.KEY_BACKSPACE and buf:
                buf.pop()
            elif ch == curses.KEY_MOUSE:
                # 编辑途中点鼠标：必须把事件取走。留着不取，下一次 get_wch 会立刻
                # 再吐一个 KEY_MOUSE，这里又不处理 → 空转死循环。
                try:
                    curses.getmouse()
                except curses.error:
                    pass
    curses.curs_set(0)
    return "".join(buf).strip()


def edit_cell(stdscr, r, c, input_y):
    global _last_click
    _last_click = (0.0, None)          # 编辑完清掉双击计时，免得改完随手再点一下又进编辑
    if c == 1 and r < FIXED_ROWS:      # 原有协议名不让改,备用行可以填
        return
    if c == 3:
        data[r][c] = "直连" if data[r][c] == "cdn" else "cdn"
        return
    new_val = input_line(stdscr, input_y, f"修改[{headers[c]}] Enter确定/Esc取消: ", data[r][c])
    if new_val is not None:
        data[r][c] = new_val


def set_slot_cli(argv):
    """非交互写表：把某个固定协议行的「域名」列改成给定值（空串 = 留空）。

    用法: edit_nodes.py <数据目录> --set-slot <协议名> <域名|->

    存在意义：菜单 11 的 Reality「SNI 来源」切换必须**同时**改 state 和这张表，
    否则下一次「5→1 配置域名表」会按表把切换推翻（表是唯一来源）。表格式只有
    本文件知道，所以写回入口也放在这里，而不是让 shell 侧自己拼 TSV。

    退出码（调用方按码分流，别只看非零）：
      0 = 已写入
      4 = 数据文件不存在（这台机器从没保存过表）→ 调用方视为「无表可写」，
          不是错误：没有表就没有能推翻切换的第二来源
      1 = 其它错误（参数不对 / 表读不出来 / 没有这个协议行）
    """
    i = argv.index("--set-slot")
    if len(argv) < i + 3:
        print("[ERROR] 用法: edit_nodes.py <数据目录> --set-slot <协议名> <域名|->",
              file=sys.stderr)
        return 1
    proto, dom = argv[i + 1], argv[i + 2]
    if dom in ("-", "--", ""):
        dom = ""

    if not os.path.exists(DATA_FILE):
        return 4
    load_file()
    # LOAD_NOTE 以 ⚠ 开头 = 表没读到/读坏了，此刻 data 里是写死在源码中的
    # example.com 默认表；照着它写回等于凭空造一张占位符表（f5be08f 那场
    # 「删光证书」事故的入口）。宁可失败。
    if LOAD_NOTE.startswith("⚠"):
        print(f"[ERROR] 配置表不可读：{LOAD_NOTE}", file=sys.stderr)
        return 1

    for r in range(FIXED_ROWS):
        if data[r][1] == proto:
            if data[r][2] == dom:
                print(f"配置表第 {r + 1} 行（{proto}）域名已是 '{dom or '空'}'，无改动")
                return 0
            data[r][2] = dom
            save_file()
            print(f"配置表已更新：第 {r + 1} 行 {proto} 域名 → "
                  f"{dom or '（留空 = 借公共大站 SNI）'}")
            return 0
    print(f"[ERROR] 配置表里没有协议行 '{proto}'", file=sys.stderr)
    return 1


def _cf_zones(token):
    """调 CF API 列该令牌能管的 zone；失败返回 None。"""
    import json
    import urllib.request
    try:
        req = urllib.request.Request(
            "https://api.cloudflare.com/client/v4/zones?per_page=50",
            headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=10) as r:
            body = json.load(r)
        if body.get("success"):
            return [z["name"] for z in body.get("result", [])]
    except Exception:
        pass
    return None


def wizard():
    """分步向导：令牌 → 域名分配 → 选账号 → 只读确认。默认进表格，--wizard 进向导。"""
    load_file()
    print(f"域名配置向导（{LOAD_NOTE}）")
    print("每步回车 = 沿用当前值；输入 q 退出不保存。\n")

    # 1) 令牌：收集现有唯一令牌，逐个确认/替换，可新增
    tokens = []
    for row in data:
        if row[0] and row[0] not in tokens:
            tokens.append(row[0])
    zone_cache = {}
    def zones_of(t):
        if t not in zone_cache:
            zone_cache[t] = _cf_zones(t) or []
        return zone_cache[t]
    print(f"── 第 1 步：Cloudflare API 令牌（现有 {len(tokens)} 个）──")
    new_tokens = []
    for i, tok in enumerate(tokens, 1):
        zones = zones_of(tok)
        zone_txt = f"可管域名: {', '.join(zones)}" if zones else "（未能验证/无 zone）"
        print(f"  账号{i}: {tok[:8]}… {zone_txt}")
        ans = input(f"  账号{i} 令牌 [回车沿用 / 粘贴新令牌替换 / d 删除]: ").strip()
        if ans.lower() == "q":
            print("已退出，未保存。"); return
        if ans.lower() == "d":
            new_tokens.append("")   # 占位，保持下标对齐
            continue
        new_tokens.append(ans or tok)
    while True:
        ans = input("  新增账号令牌 [回车跳过]: ").strip()
        if not ans:
            break
        zones = zones_of(ans)
        print(f"    {'可管域名: ' + ', '.join(zones) if zones else '⚠ 未能验证该令牌'}")
        new_tokens.append(ans)
    # 令牌写回：按原位置顺序替换，新增的放第一个空令牌行
    old_tokens = tokens[:]
    for row in data:
        if row[0] in old_tokens:
            idx = old_tokens.index(row[0])
            row[0] = new_tokens[idx] if idx < len(new_tokens) else ""

    # 2) 域名分配：逐协议问域名+模式，默认值=当前值
    print("\n── 第 2 步：域名分配 ──")
    print("回车 = 沿用当前值；输入 - 清空该行域名；Reality 两行：填域名=自有域自建，留空=借公共大站 SNI")
    print("（向导只管 7 个固定协议行，3 行备用行请用表格模式编辑）")
    for r in range(FIXED_ROWS):
        proto, dom, mode = data[r][1], data[r][2], data[r][3]
        ans = input(f"  {proto} 域名 [{dom or '空'}]: ").strip()
        if ans.lower() == "q":
            print("已退出，未保存。"); return
        if ans:
            data[r][2] = "" if ans == "-" else ans
        ans = input(f"    模式 1=cdn 2=直连 [{mode}]: ").strip()
        if ans == "1":
            data[r][3] = "cdn"
        elif ans == "2":
            data[r][3] = "直连"


    accounts = [t for t in new_tokens if t]
    print("\n── 第 2b 步：为域名选择 Cloudflare 账号 ──")
    for r in range(len(data)):
        dom = data[r][2]
        if not dom or data[r][0] in accounts:
            continue
        if not accounts:
            print(f"  ⚠ {dom} 没有可用令牌，保存后该域证书会申请失败")
            continue
        match = [t for t in accounts
                 if any(dom == z or dom.endswith("." + z) for z in zones_of(t))]
        if len(accounts) == 1:
            pick = accounts[0]
        elif len(match) == 1:
            pick = match[0]
        else:
            for i, t in enumerate(accounts, 1):
                print(f"    {i}. 账号{i}: {t[:8]}… {', '.join(zones_of(t)) or '（未能验证）'}")
            while True:
                a = input(f"  {dom} 用哪个账号 [1-{len(accounts)}，默认 1]: ").strip()
                if a.lower() == "q":
                    print("已退出，未保存。"); return
                if not a:
                    a = "1"
                if a.isdigit() and 1 <= int(a) <= len(accounts):
                    pick = accounts[int(a) - 1]
                    break
                print("    无效输入")
        data[r][0] = pick
        print(f"  {dom} → 账号{accounts.index(pick) + 1}")
    used = {row[0] for row in data if row[2]}
    for i, t in enumerate(accounts, 1):
        if t not in used:
            print(f"  ⚠ 账号{i} 没有分配任何域名，不会生效")

    # 3) 只读确认（令牌不明文）
    print("\n── 第 3 步：确认 ──")
    for r in range(FIXED_ROWS):
        acct = f"账号{accounts.index(data[r][0]) + 1}" if data[r][0] in accounts else "(无账号)"
        print(f"  {data[r][1]:<22} {data[r][2] or '(空)':<24} {data[r][3]:<6} {acct}")
    if any(r[2] == "example.com" for r in data):
        print("⚠ 还有一行是内置占位符 example.com，这样保存会删掉本机已注册的全部证书！")
    ans = input("保存？[Y/n]: ").strip().lower()
    if ans in ("", "y", "yes"):
        save_file()
        print(f"【保存成功】{SAVE_FILE}")
    else:
        print("未保存。")


def main(stdscr):
    load_file()
    curses.curs_set(0)
    stdscr.keypad(True)
    set_mouse(True)          # 终端不支持时内部置 MOUSE_OK=False，不抛错
    r, c = 0, 0
    while True:
        input_y = draw_table(stdscr, r, c)
        key = stdscr.getch()
        if key == curses.KEY_MOUSE:
            act = mouse_click()
            if act is None:
                continue
            r, c = act[1], act[2]
            if act[0] == "edit":       # 双击：与 Enter 同义
                edit_cell(stdscr, r, c, input_y)
            continue
        if key == curses.KEY_UP and r > 0:
            r -= 1
        elif key == curses.KEY_DOWN and r < len(data) - 1:
            r += 1
        elif key == curses.KEY_LEFT and c > 0:
            c -= 1
        elif key == curses.KEY_RIGHT and c < 3:
            c += 1
        elif key in (10, 13, curses.KEY_ENTER):
            edit_cell(stdscr, r, c, input_y)
        elif key in (ord("m"), ord("M")):
            # 把鼠标还给终端：拖选复制 / 右键粘贴都靠这个（开着时它们全被程序收走）
            set_mouse(not MOUSE_OK)
        elif key in (ord("s"), ord("S")):
            # example.com 是源码里的占位符（RFC 2606 保留域），不是谁的域名。
            # 带着它保存 = 落盘一份「看起来正常」的空表，下游 _purge_stale_domains
            # 会把本机真实域名全判为陈旧、连证书一起删光（实机发生过）。
            # 这里拦一道，确认后才落盘。
            if any(r[2] == "example.com" for r in data):
                safe_add(stdscr, input_y, 1, "⚠ 还有一行是内置占位符 example.com，不是你自己的域名！")
                safe_add(stdscr, input_y + 1, 1, "  这样保存会删掉本机已注册的全部证书。按 Y 仍要保存 / 其它键返回修改")
                stdscr.refresh()
                if stdscr.getch() not in (ord("y"), ord("Y")):
                    continue
            save_file()
            safe_add(stdscr, input_y, 1, f"【保存成功!】已导出到 {SAVE_FILE},按任意键继续")
            stdscr.refresh()
            stdscr.getch()
        elif key in (ord("q"), ord("Q")):
            break


if __name__ == "__main__":
    # --set-slot 走非交互分支，绝不进 curses（脚本流程里调用，没有 tty）
    if "--set-slot" in sys.argv:
        sys.exit(set_slot_cli(sys.argv))
    if "--wizard" in sys.argv:
        try:
            wizard()
        except (EOFError, KeyboardInterrupt):
            print("已退出，未保存。")
    else:
        curses.wrapper(main)
