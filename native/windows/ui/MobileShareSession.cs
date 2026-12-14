using System;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.Extensions.Logging;

namespace DeskFuse.Windows;

// One explicitly shared object per direction. The server never enumerates local
// files or clipboard history, and no remote filename becomes a filesystem path.
internal sealed class MobileShareSession : IAsyncDisposable
{
    internal const int MaxBytes = 64 << 20;
    internal const int MaxTextBytes = 64 << 10;
    internal sealed record Item(string? Filename, byte[] Data);
    private readonly string _token = Convert.ToHexString(RandomNumberGenerator.GetBytes(24));
    private readonly WebApplication _server;
    private readonly Action<Item> _received;
    private readonly CancellationTokenSource _closed = new();
    private volatile Item? _outgoing;
    private volatile string _origin = "";
    private int _uploadBusy;
    private long _expires;
    private int _disposed;

    internal MobileShareSession(IPAddress address, Action<Item> received)
    {
        if (!IsPrivate(address)) throw new ArgumentException("请选择局域网地址。");
        _received = received;
        var builder = WebApplication.CreateSlimBuilder(new WebApplicationOptions
        {
            Args = Array.Empty<string>(), ContentRootPath = AppContext.BaseDirectory,
        });
        builder.Configuration.Sources.Clear();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(options =>
        {
            options.AddServerHeader = false;
            options.Limits.MaxConcurrentConnections = 8;
            options.Limits.MaxRequestBodySize = MaxBytes;
            options.Limits.RequestHeadersTimeout = TimeSpan.FromSeconds(10);
            options.Limits.KeepAliveTimeout = TimeSpan.FromSeconds(20);
            options.Listen(address, 0, endpoint => endpoint.Protocols = HttpProtocols.Http1);
        });
        _server = builder.Build();
        _server.Run(ServeAsync);
    }

    internal static bool IsPrivate(IPAddress? address) => address?.GetAddressBytes() is
        [10, _, _, _] or [192, 168, _, _] or [172, >= 16 and <= 31, _, _];

    internal async Task<string> OpenAsync()
    {
        await _server.StartAsync(_closed.Token);
        _expires = Environment.TickCount64 + 900_000;
        _origin = _server.Urls.Single().TrimEnd('/');
        // Fragments stay out of HTTP access logs and referrer headers.
        return _origin + "/#" + _token;
    }

    internal void Publish(Item item) => _outgoing = item;
    internal void ClearIncoming() => Interlocked.Exchange(ref _uploadBusy, 0);

    private async Task ServeAsync(HttpContext context)
    {
        var req = context.Request;
        var res = context.Response;
        res.Headers["Cache-Control"] = "no-store";
        res.Headers["Referrer-Policy"] = "no-referrer";
        res.Headers["X-Content-Type-Options"] = "nosniff";
        res.Headers["Content-Security-Policy"] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
        if (_closed.IsCancellationRequested || Environment.TickCount64 >= _expires ||
            !IsPrivate(context.Connection.RemoteIpAddress) || "http://" + req.Host != _origin ||
            (req.Headers.TryGetValue("Origin", out var origin) && origin.ToString() != _origin))
        {
            res.StatusCode = 403;
            return;
        }
        if (req.Method == "GET" && req.Path == "/")
        {
            res.ContentType = "text/html; charset=utf-8";
            await res.WriteAsync(Page);
            return;
        }
        var bearer = req.Headers["Authorization"].ToString();
        if (!CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(bearer), Encoding.ASCII.GetBytes("Bearer " + _token)))
        {
            res.StatusCode = 401;
            return;
        }
        using var timed = CancellationTokenSource.CreateLinkedTokenSource(_closed.Token, context.RequestAborted);
        timed.CancelAfter(TimeSpan.FromMilliseconds(Math.Max(1, Math.Min(120_000, _expires - Environment.TickCount64))));
        if (req.Method == "GET" && req.Path == "/receive")
        {
            var item = _outgoing;
            if (item is null) { res.StatusCode = 204; return; }
            res.ContentType = item.Filename == null ? "text/plain; charset=utf-8" : "application/octet-stream";
            if (item.Filename != null) res.Headers["X-Name"] = Uri.EscapeDataString(item.Filename);
            res.ContentLength = item.Data.Length;
            await res.Body.WriteAsync(item.Data.AsMemory(), timed.Token);
            return;
        }
        if (req.Method != "POST" || (req.Path != "/file" && req.Path != "/text"))
        {
            res.StatusCode = 404;
            return;
        }
        bool file = req.Path == "/file";
        if (req.ContentLength is not long size || size <= 0 || size > (file ? MaxBytes : MaxTextBytes))
        {
            res.StatusCode = 413;
            return;
        }
        if (Interlocked.CompareExchange(ref _uploadBusy, 1, 0) != 0) { res.StatusCode = 409; return; }
        bool delivered = false;
        try
        {
            var bytes = new byte[(int)size];
            await req.Body.ReadExactlyAsync(bytes.AsMemory(), timed.Token);
            string? name = null;
            if (file)
            {
                var suggested = Uri.UnescapeDataString(req.Headers["X-Name"].ToString());
                // Keep a short display hint. Never trust directory components or control characters.
                var safe = new string(suggested.Where(c => char.IsLetterOrDigit(c) || c is '.' or '-' or '_').Take(100).ToArray());
                name = "phone-" + (safe.Trim('.').Length == 0 ? "file" : safe.Trim('.'));
            }
            timed.Token.ThrowIfCancellationRequested();
            _received(new Item(name, bytes));
            delivered = true;
            res.StatusCode = 204;
        }
        finally
        {
            if (!delivered) ClearIncoming();
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _closed.Cancel();
        _outgoing = null;
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        try { await _server.StopAsync(timeout.Token); }
        catch (OperationCanceledException) { }
        finally { await _server.DisposeAsync(); }
    }

    private const string Page = """
        <!doctype html>
        <html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>DeskFuse · 手机互传</title>
        <style>
        body{max-width:34rem;margin:3rem auto;padding:0 1.3rem;background:#f4f6fa;color:#172336;font:16px/1.6 system-ui}
        h1{font-size:1.5rem}section{background:white;border-radius:16px;padding:1rem;margin:1rem 0}
        button,input,textarea{font:inherit;max-width:100%;box-sizing:border-box}
        textarea{width:100%;border:1px solid #c9d3df;border-radius:8px;padding:8px}
        button{border:0;padding:.55rem 1rem;border-radius:10px;background:#155cc7;color:white;margin:.5rem 0}
        pre{white-space:pre-wrap;overflow-wrap:anywhere}a{display:block;overflow-wrap:anywhere}#status{color:#155397}
        </style>
        <h1>DeskFuse · 手机互传</h1><p>仅在可信局域网使用。会话 15 分钟后关闭，单个文件最大 64 MiB。</p>
        <section><textarea id="text" maxlength="16000" rows="4" placeholder="输入文字"></textarea><button id="send">发送文字</button>
        <hr><input type="file" id="file"><button id="upload">发送文件</button></section>
        <section><button id="receive">接收电脑分享</button><pre id="result"></pre><a id="download" hidden></a></section>
        <p id="status" role="status"></p>
        <script>
        const el=id=>document.getElementById(id), token=location.hash.slice(1);
        history.replaceState(null,'','/');
        const statusText=t=>el('status').textContent=t;
        async function api(path,body,name) {
          const headers={Authorization:'Bearer '+token};
          if(name) headers['X-Name']=encodeURIComponent(name);
          const r=await fetch(path,{headers,body,method:body?'POST':'GET',redirect:'error'});
          if(!r.ok)throw new Error(r.status===409?'请先在电脑上处理上一条内容。':r.status===413?'内容为空或超出上限。':'连接已失效，请重新扫码。');
          return r;
        }
        async function send(body,name) {
          if(!body||body.size===0)return statusText('请先选择文件或输入文字。');
          if(body.size>67108864)return statusText('文件超过 64 MiB。');
          statusText('发送中…');
          try { await api(name?'/file':'/text',body,name); statusText('已发送，等待电脑确认。'); }
          catch(e) { statusText(e.message); }
        }
        el('send').onclick=()=>send(el('text').value);
        el('upload').onclick=()=>{const f=el('file').files[0];send(f,f?.name)};
        el('receive').onclick=async()=>{
          const link=el('download'); if(link.hasAttribute('href'))URL.revokeObjectURL(link.href);
          link.removeAttribute('href'); link.textContent=''; el('result').textContent=''; statusText('接收中…');
          try {
            const r=await api('/receive');
            if(r.status===204)return statusText('电脑还未分享内容。');
            const name=r.headers.get('X-Name');
            if(name){link.href=URL.createObjectURL(await r.blob());link.download=decodeURIComponent(name);
              link.textContent='保存 '+link.download;link.hidden=false;}
            else el('result').textContent=await r.text();
            statusText('已接收。');
          }catch(e){statusText(e.message)}
        };
        if(!token)statusText('请从电脑重新扫码进入。');
        </script></html>
        """;
}
