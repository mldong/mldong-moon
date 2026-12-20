// 直传真实腿（隔离 MinIO）：env 未配齐时响亮 SKIP——"SKIP IS NOT A PASS" 口径与
// moon-s3 / moon-file-storage 的 live 测试同款；配齐时把直传全链真跑：
// initiate（S3 预签名 PUT）→ 客户端按凭证真 PUT（字节不过后端）→ complete（stat 回填）
// → 读回同字节 → 未上传/大小不一致负向 → abort 清对象清行 → 普通 upload/分片在 S3 后端回归。
// 尾档（stage-11）是连接复用回归：同一 S3Storage 连续请求不得新建连接——经计数代理
// （scripts/http_conn_proxy.mjs）数 accepts；无代理时只跑功能不计数。
// env：MLDONG_TEST_MINIO_ENDPOINT / _ACCESS_KEY / _SECRET_KEY / _BUCKET，
// 可选 _SECURE / _REGION / _DOMAIN。只读写本次跑出来的对象，结束尽力清理。

///|
fn opt_env(key : String) -> String {
  match @env.get_env_var(key) {
    Some(v) => v
    None => ""
  }
}

///|
/// 未配置 → 响亮 SKIP（返回 None）；配齐 → 真存储
fn live_storage() -> S3Storage? {
  let endpoint = opt_env("MLDONG_TEST_MINIO_ENDPOINT")
  let access_key = opt_env("MLDONG_TEST_MINIO_ACCESS_KEY")
  let secret_key = opt_env("MLDONG_TEST_MINIO_SECRET_KEY")
  let bucket = opt_env("MLDONG_TEST_MINIO_BUCKET")
  if endpoint.is_empty() || access_key.is_empty() || secret_key.is_empty() || bucket.is_empty() {
    println(
      "SKIP: MLDONG_TEST_MINIO_ENDPOINT/ACCESS_KEY/SECRET_KEY/BUCKET 未配齐——真实直传腿未执行（SKIP 不是 PASS）",
    )
    return None
  }
  let secure = opt_env("MLDONG_TEST_MINIO_SECURE").trim().to_owned().to_lower() == "true"
  let region = match opt_env("MLDONG_TEST_MINIO_REGION") {
    "" => "us-east-1"
    v => v
  }
  let domain = match opt_env("MLDONG_TEST_MINIO_DOMAIN") {
    "" => (if secure { "https://" } else { "http://" }) + endpoint + "/" + bucket
    v => v
  }
  Some(
    S3Storage::make({
      platform: "minio",
      endpoint,
      region,
      access_key,
      secret_key,
      bucket,
      domain,
      supports_acl: false,
      expires_seconds: 900,
    }),
  )
}

///|
/// 按凭证真 PUT（不经后端）：headers 只带凭证给的（Content-Type），不带任何凭据/密钥
async fn live_put(url : String, headers : Map[String, String], payload : Bytes) -> Int32 {
  let hs : Array[@transport.Header] = []
  for k, v in headers {
    hs.push(@transport.Header::{ name: k, value: v })
  }
  let transport = @transport.AsyncHttpTransport::new()
  let response = transport.send(@transport.Request::{
    http_method: @transport.Method::Put,
    url,
    headers: hs,
    body: @transport.RequestBody::Bytes(payload),
  }) catch {
    e => fail("真传 PUT 失败: " + live_transport_text(e))
  }
  response.body.close()
  response.status
}

///|
/// 传输失败折成一行文案（TransportError 无 Show，手动映射）
fn live_transport_text(e : @transport.TransportError) -> String {
  match e {
    Network(m) => "Network:" + m
    Timeout => "Timeout"
    InvalidRequest(m) => "InvalidRequest:" + m
    InvalidResponse(m) => "InvalidResponse:" + m
  }
}

///|
/// 按 key 清对象（测试收尾；失败只留痕不红）
async fn live_delete(storage : S3Storage, key : String) -> Unit {
  let transport = @transport.AsyncHttpTransport::new()
  let client = @s3sdk.Client::new(
    @s3sdk.Config::new(
      storage.config.endpoint,
      storage.config.region,
      @s3sdk.Credentials::new(storage.config.access_key, storage.config.secret_key),
    ),
    transport,
  )
  try {
    let _ = client.delete_object({ bucket: storage.config.bucket, key })
    ()
  } catch {
    e => {
      let _ = e
      println("live 清理 \{key} 未成功（不影响断言，人工复核）")
    }
  }
}

///|
/// 计数代理探针（连接复用档）：GET /__conns/hello 回 "counting-proxy-ok" 才算代理在位。
/// pool=false——探测连接自身不进共享池，也不污染 accepts 判据窗。端点直连 MinIO 时
/// 这条路由 404，探针判"无代理"，连接复用档只跑功能、不数连接。
async fn proxy_hello(endpoint : String) -> Bool {
  let url = "http://" + endpoint + "/__conns/hello"
  let transport = @transport.AsyncHttpTransport::new(pool=false)
  try {
    let response = transport.send(@transport.Request::{
      http_method: @transport.Method::Get,
      url,
      headers: [],
      body: @transport.RequestBody::Empty,
    })
    let status = response.status
    let body = response.body.read(64)
    response.body.close()
    status == 200 && body is Some(b) && b == b"counting-proxy-ok"
  } catch {
    _ => false
  }
}

///|
/// 计数代理读数：/__conns/count（accepts）或 /__conns/requests。pool=false——
/// 两次读之间的 accepts 增量只来自被测请求本身（末次读自身那条连接含在答案里）。
async fn proxy_count(endpoint : String, what : String) -> Int32 {
  let url = "http://" + endpoint + "/__conns/" + what
  let transport = @transport.AsyncHttpTransport::new(pool=false)
  let response = transport.send(@transport.Request::{
    http_method: @transport.Method::Get,
    url,
    headers: [],
    body: @transport.RequestBody::Empty,
  }) catch {
    e => fail("计数代理读数失败: " + live_transport_text(e))
  }
  let text = match response.body.read(64) {
    Some(bytes) =>
      @utf8.decode(bytes) catch {
        _ => fail("计数代理返回非 UTF-8: \{bytes}")
      }
    None => ""
  }
  response.body.close()
  try {
    let n : Int32 = @string.parse_int(text.trim())
    n
  } catch {
    _ => fail("计数代理返回非整数: " + text)
  }
}

///|
/// 真实直传全链（§5 对象存储可用栈验收正向+负向+回归）：
/// 预签名 PUT 真传 → complete 回填 → 回读/下载同字节 → 幂等 → 未上传/大小不一致分档 →
/// abort 清对象清行/已完成拒绝 → 普通 upload 与分片四件套在 S3 后端回归
async test "DU-LIVE 直传真链：预签名 PUT 真传 → complete → 回读/负向/abort（隔离 MinIO）" {
  let storage = match live_storage() {
    Some(s) => s
    None => return
  }
  let dao : FakeFileInfoDao = { rows: Map([]), inserted: [], updated: [], deleted: [] }
  let svc : FileInfoServiceImpl[FakeFileInfoDao, S3Storage] = { dao, storage }
  let ctx = wb_ctx()
  let payload : Bytes = b"mldong-moon direct upload live probe\n0123456789"
  let size = payload.length().to_int64()
  println("LIVE 直传真腿开始（端点/对象存储=MinIO）")
  // ── 1. initiate：服务端生成 key + 限对象 key、限 TTL 的预签名 PUT ──
  let initiated = svc.initiate_direct_upload(ctx, "live-probe.txt", "text/plain", size, "default")
  let id = initiated.file_info_id
  let key = initiated.object_key
  let cred = initiated.credential
  assert_true(key.has_prefix(key[:6].to_owned()) && key.contains(id.to_string() + ".txt"), msg="objectKey=\{key}")
  assert_eq(cred.upload_method, "PUT")
  assert_true(cred.upload_url.contains(key), msg="uploadUrl 应含对象 key")
  assert_true(cred.upload_url.contains("X-Amz-Signature="), msg="uploadUrl 应含签名")
  assert_true(cred.upload_url.contains("X-Amz-Expires=900"), msg="TTL 应进签名串")
  assert_true(cred.upload_url.has_prefix("http://"), msg="uploadUrl 应客户端可达")
  assert_eq(cred.upload_headers.get("Content-Type"), Some("text/plain"))
  assert_eq(cred.upload_fields.length(), 0)
  assert_eq(cred.file_field_name, "file")
  assert_eq(cred.expires_in, 900)
  assert_false(cred.upload_url.contains("admin@"), msg="签名 URL 不得带密钥")
  println("LIVE stage-2 未上传 complete 开始")
  assert_eq(du_complete_text(svc, ctx, id), "99999999|直传文件不存在")
  println("LIVE stage-2 完成")
  assert_eq(dao.updated.length(), 0)
  // ── 2. 客户端按凭证真 PUT（字节不过后端）──
  println("LIVE stage-3 真传 PUT 开始")
  let put_status = live_put(cred.upload_url, cred.upload_headers, payload)
  println("LIVE stage-3 PUT status=" + put_status.to_string())
  assert_eq(put_status, 200)
  // ── 3. complete：stat 校验 + 回填 ──
  println("LIVE stage-4 complete 开始")
  let done = svc.complete_direct_upload(ctx, id)
  println("LIVE stage-4 complete 完成")
  assert_eq(done.size, Some(size))
  assert_true(done.url.contains(key), msg="回填 url 应含对象 key: " + done.url)
  assert_eq(session_text(direct_upload_session(done.attr)), "completed|\{key}|\{size}|900")
  println("LIVE stage-5 幂等 complete 开始")
  // 幂等：重复 complete 同一结果，不重复 stat/写审计
  let again = svc.complete_direct_upload(ctx, id)
  assert_eq(again.url, done.url)
  assert_eq(dao.updated.length(), 1)
  println("LIVE stage-6 读回开始")
  // ── 4. 读回同字节 + 下载目标回显（受控下载同款通道）──
  assert_eq(svc.read_object(ctx, key, 0L, 65536), payload)
  println("LIVE stage-6 读回完成")
  let (target_key, name, ct) = svc.download_target(ctx, id, "")
  assert_eq(target_key, key)
  assert_eq(name, "live-probe.txt")
  assert_eq(ct, "text/plain")
  println("LIVE stage-7 大小不一致开始")
  // ── 5. 大小不一致：声明错 size，真传后 complete 拒绝 ──
  let bad = svc.initiate_direct_upload(ctx, "mismatch.txt", "application/octet-stream", size + 1L, "default")
  assert_eq(live_put(bad.credential.upload_url, bad.credential.upload_headers, payload), 200)
  assert_eq(du_complete_text(svc, ctx, bad.file_info_id), "99999999|直传文件大小不一致")
  println("LIVE stage-7 完成")
  // ── 6. abort：pending 清对象清行；已完成拒绝；重复取消＝会话不存在 ──
  println("LIVE stage-8 abort 开始")
  let aborted = svc.initiate_direct_upload(ctx, "abort-me.txt", "text/plain", size, "default")
  assert_eq(du_abort_text(svc, ctx, aborted.file_info_id), "ok")
  assert_eq(storage.stat_object(aborted.object_key), None, msg="abort 后对象应删除")
  assert_eq(du_abort_text(svc, ctx, aborted.file_info_id), "99999999|直传会话不存在")
  assert_eq(du_abort_text(svc, ctx, id), "99999999|直传会话已完成，无法取消")
  println("LIVE stage-8 完成")
  // ── 7. 回归：普通 upload 与分片四件套在 S3 后端上同样可用 ──
  println("LIVE stage-9 普通 upload 开始")
  let row = svc.upload_file(ctx, "回归.txt", b"hello s3", "text/plain", "default")
  assert_eq(row.size, Some(8L))
  let upload_key = row.path.unwrap()[1:].to_owned()
  assert_eq(svc.read_object(ctx, upload_key, 0L, 65536), b"hello s3")
  println("LIVE stage-10 分片开始")
  // S3/MinIO 分片语义：非末片 ≥5MiB 且整体 ≥5MiB（更小会 EntityTooSmall）——用真实尺寸
  let part1 : Bytes = Bytes::from_array(Array::makei(5 * 1024 * 1024, fn(_i) { b'a' }))
  let part2 : Bytes = b"s3part"
  let total = part1.length() + part2.length()
  let (fid, _) = svc.initiate_multipart(ctx, total.to_int64(), "piece.txt", "text/plain", "default")
  println("LIVE stage-10a initiate_multipart 完成 fid=" + fid.to_string())
  svc.upload_part(ctx, fid, 1, part1)
  println("LIVE stage-10b part1 完成")
  svc.upload_part(ctx, fid, 2, part2)
  println("LIVE stage-10c part2 完成")
  let merged = svc.complete_multipart(ctx, fid) catch {
    e => {
      // 合并失败也把会话 abort 掉，不给 MinIO 留孤儿分片
      let _ = try {
        svc.abort_multipart(ctx, fid)
        ()
      } catch {
        _ => ()
      }
      fail("live 合并失败: code=\{e.code()} msg=\{e.message()}")
    }
  }
  println("LIVE stage-10d complete_multipart 完成")
  assert_eq(merged.size, Some(total.to_int64()))
  let merged_key = merged.path.unwrap()[1:].to_owned()
  let expected : Array[Byte] = []
  for b in part1 {
    expected.push(b)
  }
  for b in part2 {
    expected.push(b)
  }
  assert_eq(svc.read_object(ctx, merged_key, 0L, total + 16), Bytes::from_array(expected))
  let (fid2, _) = svc.initiate_multipart(ctx, 3L, "ab.txt", "text/plain", "default")
  svc.abort_multipart(ctx, fid2)
  println("LIVE stage-10 完成")
  // ── 8. 清理本次创建的对象 ──
  live_delete(storage, key)
  live_delete(storage, bad.object_key)
  live_delete(storage, upload_key)
  live_delete(storage, merged_key)
  // ── 9. 连接复用回归（0.1.10 起）：同一 S3Storage 连续请求不新建连接 ──
  // 修复前每请求现拼 transport+client ⇒ 每请求新建连接池；修复后 moon-hutool 池进程级
  // 共享，同 origin 连续请求复用一条线。计数靠 scripts/http_conn_proxy.mjs（计数代理
  // 挡在 MinIO 前面）；无代理时本档照跑功能、跳过计数断言。
  println("LIVE stage-11 连接复用开始")
  let probe_key = "mldong-conn-reuse-probe-" + id.to_string()
  let _ = storage.stat_object(probe_key) // 预热：确保共享池里有一条活线
  let has_proxy = proxy_hello(storage.config.endpoint)
  if has_proxy {
    let c1 = proxy_count(storage.config.endpoint, "count")
    for _ in 0..<3 {
      assert_eq(storage.stat_object(probe_key), None)
    }
    let c2 = proxy_count(storage.config.endpoint, "count")
    println(
      "LIVE stage-11 accepts 增量=\{c2 - c1}（+1 是末次计数读自身的那条连接）",
    )
    assert_eq(c2 - c1, 1, msg="连接复用回归：连续 3 次 stat 不应新建连接")
  } else {
    for _ in 0..<3 {
      assert_eq(storage.stat_object(probe_key), None)
    }
    println(
      "LIVE stage-11 计数代理不在位（/__conns/hello 未命中）——复用功能档照跑，连接数未计数",
    )
  }
  println("LIVE stage-11 完成")
}
