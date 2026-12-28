"""把所有 bookmarks.*.local.txt 的控制頁網址做成瀏覽器可匯入的書籤檔 bookmarks.local.html。
部署多個區域時，每個區域一個書籤，放在「aws-vpn」資料夾裡。
用法：python make_bookmarks.py
"""
import html
import re
from pathlib import Path

here = Path(__file__).parent
items = []
for f in sorted(here.glob("bookmarks.*.local.txt")):
    m = re.search(r"https://\S+", f.read_text(encoding="utf-8-sig"))
    if m:
        name = f.name[len("bookmarks."):-len(".local.txt")]   # 例如 aws-vpn-ap-northeast-1
        items.append((name, m.group(0)))
if not items:
    raise SystemExit("找不到 bookmarks.*.local.txt，先跑 deploy.ps1")

links = "\n".join(f'        <DT><A HREF="{html.escape(u)}">{html.escape(n)}</A>' for n, u in items)
out = f"""<!DOCTYPE NETSCAPE-Bookmark-file-1>
<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
<TITLE>Bookmarks</TITLE>
<H1>Bookmarks</H1>
<DL><p>
    <DT><H3>aws-vpn</H3>
    <DL><p>
{links}
    </DL><p>
</DL><p>
"""
(here / "bookmarks.local.html").write_text(out, encoding="utf-8")
print(f"已產生 bookmarks.local.html（{len(items)} 個書籤）")
