// 匿名静态直链面 —— `GET /uploadfiles/*rest`（hub 案卷 2026-12-21 vben5 站点信息配置 §4.2）。
// 本栈此前没有任何静态挂载：upload 出口写的 `url`/`fullUrl` 形如 `/uploadfiles/yyyyMM/id.ext`，
// 但这条 URL 在本栈永远 404，直链只能靠外部 nginx 兑现——登录页/站点 logo 未登录取图因此开不了箱。
// 盘根与写侧同源（`@svc.upload_base_path()`＝env MLDONG_UPLOAD_PATH 缺省 ./uploadfiles），
// 只放开这一条 GET：`/sys/fileInfo/*` 的登录态与权限码一概不动（案卷 §4.2 全栈同口径）。

///|
/// 静态直链前缀（与 `LocalStorage.url_prefix`／`sys_file_info.url` 同一个串）。
/// 路由形状 `/uploadfiles/*rest` 与豁免形状 `/uploadfiles/**` 都从这里派生——
/// 两者不一致时豁免面吃不到路由，静态直链就会在未登录处吃 99990403，所以只留一处字面量。
pub const STATIC_URL_PREFIX : String = "/uploadfiles"

///|
/// 静态直链的鉴权片段。单独成一片而不是并进 `fileinfo_policy()`：那边的豁免语义是
/// "凭证即签名 token 的取流端"，且它的守卫把 exempt 条数钉死在 1 条——混在一起下次谁改
/// 都分不清哪条豁免该存在。豁免面覆盖整条 `/uploadfiles/**`（鉴权层不再细分），
/// 取流那一步由 `static_object_key` 把点开头段（含分片暂存目录 `.multipart`）挡成 404。
pub fn static_policy() -> @guard.RoutePolicy {
  @guard.RoutePolicy::new().exempt(STATIC_URL_PREFIX + "/**")
}

///|
/// 注册匿名静态取流路由（root 由装配期传入，测试可换盘根）。
/// moonback 的 `*rest` 是 catch-all，捕获值已去首尾斜杠并折叠重复分隔符
/// （trie.mbt `normalize_catch_all`）；空捕获段（只打 `/uploadfiles`）与目录都落 404。
pub fn[S : @port.TokenStore, P : @port.PermissionProvider] register_static_files(
  ctx : @mb.ModuleContext,
  root : String,
  g : @mbguard.Guard[S, P],
) -> Unit raise {
  let storage = @svc.LocalStorage::make(root)
  let static_handler : @mb.Handler = async fn(request, responder) {
    match static_object_key(path_param_of(request, "rest")) {
      None => send_static_not_found(responder)
      Some(key) => stream_local(storage, key, responder)
    }
  }
  g.get(ctx, STATIC_URL_PREFIX + "/*rest", static_handler)
}

///|
/// 静态 URL 段 → 存储键；判不过返回 `None`（调用方回 404，不外泄存储路径）。
/// 三道闸，缺一都可能被绕：
/// ① **先百分号解码**：moonback 不解码请求路径，`%2e%2e%2f..%2fwin.ini` 原样落到这里，
///    不解码的话它只是"一个查不到的文件名"——404 是碰巧对，判据必须确定而不是靠运气。
/// ② 逐段判：空段、点开头段（`.`/`..` 连同存储层的私有命名空间 `.multipart` 一起落这一条）、
///    反斜杠、控制字符一律拒。反斜杠在 native Windows 上被 `@fs` 当分隔符
///    （`a\..\b` 等于 `a/../b`），不能只按 `/` 切。
///    写侧产出的段永远不以点开头（`yyyyMM` 数字段 + `{objectId}.ext` 数字名 + objectType 正则
///    `^[a-z0-9_-]{1,32}$` 不含 `.`），所以这条不吃合法对象——它保的是 `file_storage.mbt`
///    那句"点开头目录 url 打不到"：有了匿名静态面，那句话只有在这里显式拦才成立。
/// ③ 通过后仍是 root 之内的相对键——没有 `..` 段就拼不出越根的绝对路径。
/// 存储侧 `local_object_path`（file_storage.mbt）是第二层同族闸：两处写法独立，
/// 任一处漂移另一处仍然拦得住，越界读不会只靠单点。
pub fn static_object_key(raw : StringView) -> String? {
  let text = percent_decode(raw.to_owned())
  if text.is_empty() {
    return None
  }
  let chars = text.to_array()
  let segs : Array[String] = []
  let mut buf : Array[Char] = []
  let mut i = 0
  while i <= chars.length() {
    let is_end = i == chars.length()
    let ch = if is_end { '/' } else { chars[i] }
    if is_end || ch == '/' {
      let seg = String::from_array(buf)
      buf = []
      if seg.is_empty() || seg.has_prefix(".") {
        return None
      }
      segs.push(seg)
    } else if ch == '\\' || ch.to_int() < 32 || ch.to_int() == 127 {
      return None
    } else {
      buf.push(ch)
    }
    i = i + 1
  }
  let mut out = ""
  for s in segs {
    if !out.is_empty() {
      out = out + "/"
    }
    out = out + s
  }
  Some(out)
}

///|
/// 百分号解码（`%XX` 逐字节还原，非法转义按字面量保留——解码结果再交给闸②复判，
/// 所以 `%252e` 这种二次编码只会变成一个查不到的名字，不会漏成穿越）。
/// 解码在**字节**层做（中文文件名是多字节），末尾统一 utf8 容错解码。
fn percent_decode(text : String) -> String {
  let chars = text.to_array()
  let out : Array[Byte] = []
  let mut i = 0
  while i < chars.length() {
    let ch = chars[i]
    let esc =
      if ch == '%' && i + 2 < chars.length() {
        match (hex_value(chars[i + 1]), hex_value(chars[i + 2])) {
          (Some(h), Some(l)) => Some(h * 16 + l)
          _ => None
        }
      } else {
        None
      }
    match esc {
      Some(v) => {
        out.push(v.to_byte())
        i = i + 3
      }
      None => {
        push_char_bytes(out, ch)
        i = i + 1
      }
    }
  }
  @utf8.decode_lossy(Bytes::from_array(out)[:])
}

///|
fn push_char_bytes(out : Array[Byte], ch : Char) -> Unit {
  for b in @utf8.encode(ch.to_string()) {
    out.push(b)
  }
}

///|
/// 单个十六进制字符的值，非十六进制返回 None（不用 `@string.parse_int`：那会把
/// `"%2g"` 之类当成别的形状吃掉，这里要的是"不是十六进制就按字面量"）
fn hex_value(ch : Char) -> Int? {
  let v = ch.to_int()
  if v >= 48 && v <= 57 {
    Some(v - 48)
  } else if v >= 97 && v <= 102 {
    Some(v - 97 + 10)
  } else if v >= 65 && v <= 70 {
    Some(v - 65 + 10)
  } else {
    None
  }
}

///|
/// 扩展名（小写；无扩展名空串）。只取最后一个 `/` 之后的末段，避免
/// `a.png/b` 这种键把 `png` 当成文件后缀。
fn static_ext(key : String) -> String {
  let mut dot = -1
  let mut slash = -1
  let mut i = 0
  for ch in key {
    if ch.to_int() == 46 {
      dot = i
    } else if ch.to_int() == 47 {
      slash = i
    }
    i = i + 1
  }
  if dot > slash && dot + 1 < key.length() {
    key[dot + 1:].to_owned().to_lower()
  } else {
    ""
  }
}

///|
/// Content-Type 按扩展名给（静态服务器的常规做法——本端点不查台账，行可能早被 remove，
/// 台账里的 content_type 列指望不上）。表外一律 `application/octet-stream`：
/// 宁可让浏览器存盘，也不把未知字节当文本/脚本渲染。
pub fn static_content_type(key : String) -> String {
  match static_ext(key) {
    "png" => "image/png"
    "jpg" | "jpeg" => "image/jpeg"
    "gif" => "image/gif"
    "webp" => "image/webp"
    "avif" => "image/avif"
    "bmp" => "image/bmp"
    "ico" => "image/x-icon"
    "svg" => "image/svg+xml"
    "tif" | "tiff" => "image/tiff"
    "heic" => "image/heic"
    "mp3" => "audio/mpeg"
    "wav" => "audio/wav"
    "ogg" => "audio/ogg"
    "m4a" => "audio/mp4"
    "mp4" => "video/mp4"
    "webm" => "video/webm"
    "mov" => "video/quicktime"
    "css" => "text/css"
    "js" => "text/javascript"
    "mjs" => "text/javascript"
    "json" => "application/json"
    "txt" | "text" | "log" | "csv" => "text/plain"
    "md" => "text/markdown"
    "xml" => "application/xml"
    "pdf" => "application/pdf"
    "zip" => "application/zip"
    "gz" => "application/gzip"
    "tar" => "application/x-tar"
    "apk" => "application/vnd.android.package-archive"
    "woff" => "font/woff"
    "woff2" => "font/woff2"
    "ttf" => "font/ttf"
    "otf" => "font/otf"
    _ => "application/octet-stream"
  }
}

///|
/// 分块搬运本地盘对象（与 `/sys/fileInfo/download` 同一条形状）：
/// **先取首块再发头**——文件不存在/是目录/越根时头还没写出去，才回得掉真 404；
/// 头已出＝只能断流，再拼 JSON 会把信封写进文件体（客户端拿到脏字节）。
/// 一块 64KB，取到短块即结束，整对象不进内存。
async fn stream_local(storage : @svc.LocalStorage, key : String, responder : @mb.Responder) -> Unit {
  let mut headers_out = false
  try {
    let mut chunk = storage.read_object(key, 0L, DOWNLOAD_CHUNK)
    let writer = responder.respond(
      status=200,
      headers=[
        ("Content-Type", static_content_type(key)),
        // 静态面按自己的扩展名说话，别让浏览器猜（上传件的字节由调用方给）
        ("X-Content-Type-Options", "nosniff"),
      ],
    ) catch {
      // 头都发不出去＝传输故障，不是"文件不存在"
      _ => raise @core.MldongError::Internal("静态响应写出失败")
    }
    headers_out = true
    let mut offset = chunk.length().to_int64()
    let mut more = true
    while more {
      let n = chunk.length()
      if n > 0 {
        writer.write(chunk) catch {
          _ => ()
        }
        writer.flush() catch {
          _ => ()
        }
      }
      if n < DOWNLOAD_CHUNK {
        more = false
      } else {
        chunk = storage.read_object(key, offset, DOWNLOAD_CHUNK)
        offset = offset + n.to_int64()
      }
    }
  } catch {
    _ => if !headers_out {
      send_static_not_found(responder)
    }
  }
}

///|
/// 静态面的失败出口：**真 404**，不是 200 信封。这条通道喂的是 `<img>`/`<link>`，
/// 套上"HTTP 恒 200 + body code"会让浏览器把 JSON 当图片解（破图且无提示），
/// 也让外部静态缓存层把错误存成有效资源——与 `/sys/fileInfo/preview/**` 同一取舍。
async fn send_static_not_found(responder : @mb.Responder) -> Unit {
  responder.send_json(
    preview_error_body(404, "文件不存在"),
    status=404,
    headers=[("Content-Type", "application/json; charset=utf-8")],
  ) catch {
    _ => ()
  }
}
