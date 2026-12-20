#!/usr/bin/env node
// 连接计数转发代理：把 HTTP 流量转发到目标 S3/MinIO，按客户端侧统计「新建连接数」
// （accepts）与「转发请求数」（requests）。同 moon-hutool scripts/http_live_harness.mjs
// 的 accepts 口径：一条连接只数一次——keep-alive 复用同一连接不再数第二遍。
//
// 用途：DU-LIVE「连接复用」回归腿（modules/sys/service/fileinfo_direct_upload_live_wbtest.mbt
// 的连接复用档）的计数工装：同一 S3Storage 连续请求，连接复用修复前 accepts==requests，
// 修复后 accepts 显著小于 requests（同 origin 同池）。
//
// 跑法（两个进程）：
//   node scripts/http_conn_proxy.mjs <target host:port> [listen-port]
//   node scripts/http_conn_proxy.mjs 192.168.1.160:9000 19000
// 然后把测试 env 的 MLDONG_TEST_MINIO_ENDPOINT 指到代理（127.0.0.1:19000），代理再把
// 请求原样转给 target。签名（SigV4）按请求行/头算，代理不改写字节，Host 两端一致，
// 签名校验不受影响。
//
// 端点（代理自身回答，不转发）：
//   GET /__conns/hello     → "counting-proxy-ok"（测试侧判「面前是计数代理」的探针）
//   GET /__conns/count     → accepts（整型文本）
//   GET /__conns/requests  → requests（整型文本）
// 其余请求 → 转发到 target。上游连接按请求新建、应答按响应自身分帧（content-length /
// chunked / 关线定界）收完即弃（代理不缓存上游连接）；请求体泵完**不**给上游发 FIN
// （半关会让部分 S3 端点把请求当客户端中止、回 499）——应答收完才断上游。
// 客户端 keep-alive 语义不受影响——被测的复用发生在客户端↔代理这一段，正是计数面。
import http from 'node:http';
import net from 'node:net';

const target = process.argv[2];
const port = Number(process.argv[3] || 19000);
if (!target) {
  console.error('usage: node http_conn_proxy.mjs <target host:port> [listen-port]');
  process.exit(2);
}
const idx = target.lastIndexOf(':');
if (idx < 0) {
  console.error('target must be host:port, got: ' + target);
  process.exit(2);
}
const thost = target.slice(0, idx);
const tport = Number(target.slice(idx + 1));

let accepts = 0;
let requests = 0;
const CLIENT_PORTS = new Set(); // 客户端源端口：一条客户端连接只数一次

/** 解析上游应答头；形状不对返回 null。 */
function parseResponseHead(buf) {
  const sep = buf.indexOf('\r\n\r\n');
  if (sep < 0) {
    return null;
  }
  const head = buf.toString('latin1', 0, sep);
  const lines = head.split('\r\n');
  const m = lines[0].match(/^HTTP\/1\.[01] (\d{3})/);
  if (!m) {
    return null;
  }
  const headers = {};
  for (let i = 1; i < lines.length; i += 1) {
    const line = lines[i];
    const ci = line.indexOf(':');
    if (ci < 0) {
      continue;
    }
    const name = line.slice(0, ci).toLowerCase();
    const value = line.slice(ci + 1).trim();
    if (name === 'connection' || name === 'keep-alive') {
      // 逐跳头交给 Node 自己管，剥掉避免写头冲突
      continue;
    }
    headers[name] = value;
  }
  return { status: Number(m[1]), headers, rest: buf.slice(sep + 4) };
}

function forward(req, res) {
  requests += 1;
  let done = false;
  const finish = () => {
    if (done) {
      return;
    }
    done = true;
    if (!res.writableEnded) {
      res.end();
    }
    upstream.destroy();
  };
  const upstream = net.connect(tport, thost, () => {
    let head = `${req.method} ${req.url} HTTP/1.1\r\n`;
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i];
      if (name.toLowerCase() === 'connection') {
        continue; // 上游逐跳头
      }
      head += `${name}: ${req.rawHeaders[i + 1]}\r\n`;
    }
    head += '\r\n';
    upstream.write(head);
    // 请求体泵完不 end（不给上游发 FIN——半关会被 S3 端点判成客户端中止回 499）
    req.pipe(upstream, { end: false });
  });
  let buf = Buffer.alloc(0);
  let headParsed = false;
  let bodyLen = 0; // 期望体长；-1 = chunked/关线定界
  let bodyGot = 0;
  let tail = Buffer.alloc(0); // chunked 结尾探测用的小尾巴
  upstream.on('data', (chunk) => {
    if (headParsed) {
      bodyGot += chunk.length;
      if (chunk.length > 0 && !res.writableEnded) {
        res.write(chunk);
      }
      if (bodyLen < 0) {
        tail = Buffer.concat([tail, chunk]);
        if (tail.length > 32) {
          tail = tail.slice(tail.length - 32);
        }
        if (tail.includes(Buffer.from('\r\n0\r\n\r\n'))) {
          finish();
        }
      } else if (bodyGot >= bodyLen) {
        finish();
      }
      return;
    }
    buf = Buffer.concat([buf, chunk]);
    const parsed = parseResponseHead(buf);
    if (!parsed) {
      if (buf.length > 65536) {
        if (!res.headersSent) {
          res.writeHead(502, { 'content-type': 'text/plain' });
        }
        res.end('upstream response head unparseable');
        done = true;
        upstream.destroy();
      }
      return;
    }
    headParsed = true;
    res.writeHead(parsed.status, parsed.headers);
    const cl = parsed.headers['content-length'];
    const noBody = req.method === 'HEAD' || parsed.status === 204 || parsed.status === 304;
    if (cl !== undefined) {
      bodyLen = Number(cl);
      bodyGot = parsed.rest.length;
      if (parsed.rest.length > 0 && !res.writableEnded) {
        res.write(parsed.rest);
      }
      if (noBody || bodyGot >= bodyLen) {
        finish();
      }
    } else if (noBody) {
      finish();
    } else {
      bodyLen = -1; // 无 content-length 的实体：chunked 或关线定界
      if (parsed.rest.length > 0 && !res.writableEnded) {
        res.write(parsed.rest);
      }
    }
  });
  upstream.on('end', () => finish());
  upstream.on('error', (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { 'content-type': 'text/plain' });
    }
    if (!done) {
      done = true;
      if (!res.writableEnded) {
        res.end('upstream error: ' + err.message);
      }
      upstream.destroy();
    }
  });
  upstream.on('close', () => {
    if (!headParsed && !res.headersSent && !done) {
      res.writeHead(502, { 'content-type': 'text/plain' });
    }
    finish();
  });
  res.on('close', () => upstream.destroy());
}

const server = http.createServer((req, res) => {
  const path = (req.url || '').split('?')[0];
  if (path === '/__conns/hello') {
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('counting-proxy-ok');
    return;
  }
  if (path === '/__conns/count') {
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end(String(accepts));
    return;
  }
  if (path === '/__conns/requests') {
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end(String(requests));
    return;
  }
  forward(req, res);
});

server.on('connection', (socket) => {
  if (!CLIENT_PORTS.has(socket.remotePort)) {
    CLIENT_PORTS.add(socket.remotePort);
    accepts += 1;
  }
});

server.on('error', (err) => {
  console.error('proxy error: ' + err.message);
  process.exit(1);
});

process.on('SIGINT', () => {
  console.log(`final accepts=${accepts} requests=${requests}`);
  process.exit(0);
});

server.listen(port, '127.0.0.1', () => {
  console.log(`counting proxy 127.0.0.1:${port} -> ${thost}:${tport}`);
});
