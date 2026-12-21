// 匿名静态直链的取流安全检查（案卷 2026-12-21 §4.2 MoonBit 行；验收判据 5-5）。
// 处理器本体（responder/Request）在包外造不出来，能钉的两层都钉在这：
//   ① 纯函数 `static_object_key`：URL 段 → 存储键的三道闸（编码还原 / 逐段判 / 无 `..` 即越不出根）；
//   ② `static_content_type`：按扩展名给类型，表外一律 octet-stream；
//   ③ 真盘腿：闸放行的键读回同字节，缺失/目录/根外都归一成「文件不存在」＝处理器的 404 档。

///|
/// 测试临时目录：env WB_TEST_TMPDIR 优先（沙箱/CI 指定可写区），缺省系统临时目录。
/// 与 service 包同名腿同法（fileinfo_direct_upload_wbtest.mbt）
async fn sf_tmpdir(prefix : String) -> String raise {
  match @env.get_env_var("WB_TEST_TMPDIR") {
    Some(base) => {
      @fs.mkdir(base, recursive=true, allow_exist=true)
      base + "/" + prefix + @core.next_id().to_string()
    }
    None => @fs.tmpdir(prefix=prefix)
  }
}

///|
/// 读一个键，把结果折成可比对的串（正例回字节、负例回 "码|文案"）
async fn sf_read(st : @svc.LocalStorage, key : String) -> String {
  try {
    let data = st.read_object(key, 0L, DOWNLOAD_CHUNK)
    "ok|" + @utf8.decode_lossy(data[:])
  } catch {
    e => "\{e.code()}|\{e.message()}"
  }
}

///|
test "SF1 键闸正例：常规/多级/中文/点开头文件名/百分号空格都算合法键" {
  let ok_cases : Array[(String, String)] = [
    ("202612/1850000000000000001.png", "202612/1850000000000000001.png"),
    ("site/202612/1850000000000000002.ico", "site/202612/1850000000000000002.ico"),
    ("202612/中文名.txt", "202612/中文名.txt"),
    ("202612/a/b/c.png", "202612/a/b/c.png"),
    ("202612/1.png", "202612/1.png"),
    // %20 是真空格，不是分隔符
    ("202612/a%20b.png", "202612/a b.png"),
    // 编码后的中文照样还原成合法键
    ("%E4%B8%AD.png", "中.png"),
    // 二次编码：还原一次只得到字面 %2e%2e%2fx（没有斜杠、没有上跳段），它是个查不到的文件名
    ("%252e%252e%252fx", "%2e%2e%2fx"),
  ]
  for (raw, want) in ok_cases {
    assert_eq(static_object_key(raw[:]), Some(want), msg="raw=\{raw}")
  }
}

///|
test "SF2 键闸负例：.. / 点开头段 / 反斜杠 / 空段 / 控制字符 / 编码穿越一律 None（＝404 档）" {
  let bad_cases : Array[String] = [
    // 空与只到前缀
    "",
    "/",
    "//",
    "202612//x.png",
    "/202612/x.png",
    // 点开头段：`.` / `..` / 存储层私有命名空间（分片暂存 `.multipart`）
    "./x.png",
    "202612/./x.png",
    "..",
    "../secret.txt",
    "202612/../secret.txt",
    "..%2f..%2fsecret.txt",
    ".multipart/1850000000000000000/part_00001",
    "202612/.hidden.png",
    "...",
    // 编码穿越（还原后落在 `..` 段上）
    "%2e%2e/secret.txt",
    "%2E%2E%2Fsecret.txt",
    "202612/%2e%2e/secret.txt",
    "%2e%2e%2f%2e%2e%2fwindows/win.ini",
    // 反斜杠（native Windows 上 @fs 认它当分隔符）
    "202612\\..\\secret.txt",
    "..\\secret.txt",
    "202612\\x.png",
    "202612%5cx.png",
    // 控制字符/NUL/换行
    "202612/a%00b.png",
    "202612/a%0ab.png",
  ]
  for raw in bad_cases {
    assert_eq(static_object_key(raw[:]), None, msg="应被拒: \{raw}")
  }
  // 拒出来的键里绝不可能出现上跳段（正例侧的不变量，双保险）
  for raw in ["site/202612/1.ico", "202612/%20.png"] {
    match static_object_key(raw[:]) {
      Some(k) => assert_false(k.contains(".."), msg="\{raw} → \{k} 含上跳段")
      None => fail("\{raw} 应为合法键")
    }
  }
}

///|
test "SF3 Content-Type 按扩展名给，表外与无后缀一律 octet-stream" {
  let cases : Array[(String, String)] = [
    ("202612/1.png", "image/png"),
    ("202612/1.JPG", "image/jpeg"),
    ("site/202612/favicon.ico", "image/x-icon"),
    ("site/202612/logo.svg", "image/svg+xml"),
    ("202612/a.css", "text/css"),
    ("202612/a.txt", "text/plain"),
    ("202612/a.json", "application/json"),
    ("202612/a.apk", "application/vnd.android.package-archive"),
    ("202612/a.woff2", "font/woff2"),
    // 未知/无后缀/点号在目录段上：不给浏览器猜的机会
    ("202612/a.unknownext", "application/octet-stream"),
    ("202612/1850000000000000001", "application/octet-stream"),
    ("a.png/b", "application/octet-stream"),
    ("202612/.hidden", "application/octet-stream"),
  ]
  for (key, want) in cases {
    assert_eq(static_content_type(key), want, msg="key=\{key}")
  }
}

///|
/// 真盘腿（与处理器 stream_local 的首块探测同一步）：
/// 正例读回同字节、空文件回空块仍是"存在"（200），缺失/目录/根外都归一成
/// 99999999|文件不存在 —— 处理器据此发真 404，不外泄存储路径；
/// 点开头段（分片暂存 `.multipart`）由键闸独力挡住，存储层不看这一点。
async test "SF4 真盘腿：闸后键读回同字节，缺失/目录/越根同档" {
  let base = sf_tmpdir("wb-static-")
  let root = base + "/files"
  @fs.mkdir(root + "/202612", recursive=true, allow_exist=true) catch {
    _ => ()
  }
  @fs.write_file(root + "/202612/1.png", b"png-bytes", append=false) catch {
    _ => ()
  }
  @fs.write_file(root + "/202612/empty.txt", b"", append=false) catch {
    _ => ()
  }
  @fs.write_file(base + "/secret.txt", b"outside-root", append=false) catch {
    _ => ()
  }
  let st = @svc.LocalStorage::make(root)
  // ① 闸放行 + 读回同字节
  let key = static_object_key("202612/1.png")
  match key {
    Some(k) => assert_eq(sf_read(st, k), "ok|png-bytes")
    None => fail("202612/1.png 应为合法键")
  }
  // ② 空文件＝存在且零字节（首块空块是读结束信号，不是"不存在"）
  match static_object_key("202612/empty.txt") {
    Some(k) => assert_eq(sf_read(st, k), "ok|")
    None => fail("202612/empty.txt 应为合法键")
  }
  // ③ 缺失
  assert_eq(sf_read(st, "202612/missing.png"), "99999999|文件不存在")
  // ④ 目录（分块读不是静态服务该吐的东西）
  assert_eq(sf_read(st, "202612"), "99999999|文件不存在")
  // ⑤ 越根：键闸先拒（None），绕开键闸仍有存储侧第二层同族闸
  assert_eq(static_object_key("../secret.txt"), None)
  assert_eq(static_object_key("%2e%2e/secret.txt"), None)
  assert_eq(sf_read(st, "../secret.txt"), "99999999|文件不存在")
  assert_eq(sf_read(st, "..\\secret.txt"), "99999999|文件不存在")
  // ⑥ 点开头私有命名空间：盘上真读得到（存储层不看点开头），唯一挡住它的是键闸——
  //    豁免面覆盖整条 /uploadfiles/**，"分片暂存件匿名可读"不能指望"uploadId 猜不到"
  @fs.mkdir(root + "/.multipart/1850000000000000000", recursive=true, allow_exist=true) catch {
    _ => ()
  }
  @fs.write_file(
    root + "/.multipart/1850000000000000000/part_00001",
    b"staged",
    append=false,
  ) catch {
    _ => ()
  }
  assert_eq(static_object_key(".multipart/1850000000000000000/part_00001"), None)
  assert_eq(sf_read(st, ".multipart/1850000000000000000/part_00001"), "ok|staged")
  @fs.rmdir(base, recursive=true) catch {
    _ => ()
  }
}
