#!/bin/zsh
cd "$(dirname "$0")"
IP=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo "127.0.0.1")
PORT=8765
echo "=================================================="
echo "📦 耗材比例计算器 - 原生安卓 APK 局域网下载服务"
echo "=================================================="
echo "请确保安卓手机与电脑连接同一个 Wi-Fi，在手机浏览器打开："
echo ""
echo "   👉  http://${IP}:${PORT}"
echo ""
echo "打开后点击页面顶部的绿色按钮「点击下载 .apk」并安装即可！"
echo "安装完成后即可关闭此窗口，手机以后断网也能独立全屏使用。"
echo "=================================================="
python3 -c "
import http.server, socketserver
class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {
        **http.server.SimpleHTTPRequestHandler.extensions_map,
        '.apk': 'application/vnd.android.package-archive',
    }
    def end_headers(self):
        self.send_header('Cache-Control', 'no-store, no-cache, must-revalidate, max-age=0')
        super().end_headers()
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(('0.0.0.0', ${PORT}), Handler) as httpd:
    httpd.serve_forever()
"
