"""Generate docs/assets/architecture-{light,dark}.svg, the animated README diagram.

Usage: python3 docs/assets/gen_architecture.py docs/assets
Colours follow DESIGN.md. Animations are CSS and SMIL, so they play in
GitHub's image view and stop with prefers-reduced-motion.
"""
import sys
THEMES = {
 "light": dict(bg="#F6F6F7", surface="#FFFFFF", border="#D4D4D8", text="#18181B", sub="#52525B",
               media="#18181B", live="#E5372B", ctrl="#2563EB", ok="#15803D", engine="#FFFFFF"),
 "dark":  dict(bg="#0B0B0C", surface="#161618", border="#3F3F46", text="#F4F4F5", sub="#A1A1AA",
               media="#F4F4F5", live="#F04438", ctrl="#3B82F6", ok="#22C55E", engine="#111113"),
}
W, H = 1000, 520

def box(x, y, w, h, title, sub=None, cls="card", rx=12):
    s = f'<rect class="{cls}" x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}"/>'
    cy = y + h / 2 + (0 if sub is None else -7)
    s += f'<text class="t" x="{x+w/2}" y="{cy+5}">{title}</text>'
    if sub:
        s += f'<text class="s" x="{x+w/2}" y="{cy+22}">{sub}</text>'
    return s

def flow(d, cls, dur, pid, dot=True, begin="0s"):
    s = f'<path id="{pid}" class="{cls}" d="{d}"/>'
    if dot:
        s += (f'<circle class="dot-{cls}" r="4"><animateMotion dur="{dur}" begin="{begin}" '
              f'repeatCount="indefinite" rotate="auto"><mpath href="#{pid}"/></animateMotion></circle>')
    return s

def svg(theme):
    c = THEMES[theme]
    css = f"""
    .bg{{fill:{c['bg']}}}
    .card{{fill:{c['surface']};stroke:{c['border']};stroke-width:1.5}}
    .engine{{fill:{c['engine']};stroke:{c['text']};stroke-width:2}}
    .stage{{fill:{c['surface']};stroke:{c['border']};stroke-width:1.5}}
    .yt{{fill:{c['surface']};stroke:{c['live']};stroke-width:2}}
    .t{{font:600 15px -apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif;fill:{c['text']};text-anchor:middle}}
    .s{{font:12px -apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif;fill:{c['sub']};text-anchor:middle}}
    .h{{font:700 12px -apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif;fill:{c['sub']};letter-spacing:.12em}}
    .lbl{{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;fill:{c['sub']}}}
    .media{{fill:none;stroke:{c['media']};stroke-width:2.5;stroke-dasharray:10 8;animation:run 1.2s linear infinite}}
    .out{{fill:none;stroke:{c['live']};stroke-width:3;stroke-dasharray:10 8;animation:run .9s linear infinite}}
    .ctrl{{fill:none;stroke:{c['ctrl']};stroke-width:2;stroke-dasharray:4 6;animation:run 2.4s linear infinite}}
    .dot-media{{fill:{c['media']}}} .dot-out{{fill:{c['live']}}} .dot-ctrl{{fill:{c['ctrl']}}}
    .badge{{fill:{c['live']}}} .badgetext{{font:700 11px -apple-system,Helvetica,Arial,sans-serif;fill:#fff;text-anchor:middle;letter-spacing:.08em}}
    .blink{{animation:blink 1.6s ease-in-out infinite}}
    .ok{{fill:{c['ok']}}}
    @keyframes run{{to{{stroke-dashoffset:-36}}}}
    @keyframes blink{{50%{{opacity:.35}}}}
    @media (prefers-reduced-motion:reduce){{.media,.out,.ctrl,.blink{{animation:none}} circle{{display:none}}}}
    """
    p = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" '
         f'aria-label="Stephania architecture: HDMI, phone cameras and audio flow through the on-device engine to YouTube Live; Connect and Studio manage it over the LAN.">',
         f'<style>{css}</style>', f'<rect class="bg" width="{W}" height="{H}" rx="20"/>']
    # section headers
    p += [f'<text class="h" x="30" y="40">INPUTS</text>',
          f'<text class="h" x="290" y="40">STEPHANIA · RASPBERRY PI 5</text>',
          f'<text class="h" x="820" y="40">OUTPUT</text>',
          f'<text class="h" x="30" y="336">MANAGEMENT</text>']
    # inputs
    p.append(box(30, 70, 190, 62, "HDMI slides", "USB capture · V4L2"))
    p.append(box(30, 150, 190, 62, "Phone cameras", "front + rear · WebRTC"))
    p.append(box(30, 230, 190, 62, "Audio", "HDMI · mic · ALSA"))
    # engine
    p.append(f'<rect class="engine" x="270" y="58" width="500" height="250" rx="18"/>')
    p.append('<text class="t" x="520" y="88">engine (Rust)</text>')
    p.append('<text class="s" x="520" y="106">no media ever leaves this box except the stream</text>')
    stages = [(290, "Sources", "decode"), (410, "Compositor", "scenes · fades"), (530, "Encode", "x264 + AAC"), (650, "RTMPS", "rustls")]
    for x, t, s in stages:
        p.append(box(x, 150, 100, 62, t, s, cls="stage", rx=10))
    p.append('<text class="s" x="520" y="250">a phone or browser failure never stops a healthy HDMI broadcast</text>')
    p.append('<text class="s" x="520" y="272">signed A/B updates · automatic rollback</text>')
    # media flows
    p.append(flow("M220 101 C 255 101, 255 171, 290 171", "media", "1.6s", "f1"))
    p.append(flow("M220 181 L 290 181", "media", "1.2s", "f2", begin=".3s"))
    p.append(flow("M220 261 C 255 261, 255 191, 290 191", "media", "1.6s", "f3", begin=".6s"))
    p.append(flow("M390 181 L 410 181 M510 181 L 530 181 M630 181 L 650 181", "media", "1s", "f4", dot=False))
    # one packet travelling through all four stages
    p.append('<path id="f5" d="M300 181 L 740 181" fill="none" stroke="none"/>'
             '<circle class="dot-media" r="4"><animateMotion dur="2.4s" repeatCount="indefinite">'
             '<mpath href="#f5"/></animateMotion></circle>')
    p.append(flow("M750 181 L 860 181", "out", "1s", "f8"))
    # output
    p.append(box(860, 135, 110, 92, "YouTube", "Live · RTMPS", cls="yt"))
    p.append('<g class="blink"><rect class="badge" x="891" y="113" width="48" height="20" rx="10"/><text class="badgetext" x="915" y="127">LIVE</text></g>')
    # control plane
    p.append(box(30, 392, 180, 70, "Stephania Connect", "phone · iOS / Android"))
    p.append(box(250, 392, 170, 70, "Stephania Studio", "any browser on the LAN"))
    p.append(box(460, 392, 160, 70, "control", "Ruby · REST + SSE"))
    p.append(box(660, 392, 140, 70, "maintenance", "SSH certificates"))
    p.append(box(830, 392, 140, 70, "provisioning", "BLE · BlueZ"))
    p.append(flow("M150 392 C 150 340, 520 340, 520 392", "ctrl", "2.6s", "c1"))
    p.append('<text class="lbl" x="268" y="378">HTTPS · pinned TLS</text>')
    p.append(flow("M420 427 L 460 427", "ctrl", "1.4s", "c2"))
    p.append(flow("M560 392 L 560 308", "ctrl", "1.8s", "c3"))
    p.append('<text class="lbl" x="568" y="352">JSON IPC</text>')
    p.append(flow("M620 427 L 660 427", "ctrl", "1.4s", "c5"))
    p.append(flow("M90 462 C 90 506, 900 506, 900 462", "ctrl", "3.2s", "c4"))
    p.append('<text class="lbl" x="390" y="512">Bluetooth LE: claim · Wi-Fi · enroll</text>')
    p.append('</svg>')
    return "".join(p)

for t in THEMES:
    open(f"{sys.argv[1]}/architecture-{t}.svg", "w").write(svg(t) + "\n")
