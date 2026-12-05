// 外部预览签名直链判据（框架 issue 2026-12-05 案卷 §3.2）——白盒测试
// 与 fastapi tests/test_preview_link.py、goframe utility/preview_link_test.go、
// laravel tests/Unit/PreviewLinkTest.php 同套：跨语言锚点、签验闭环、两档失败、
// 形状畸形、文件名带后缀、开/关两态出口形状。

const TEST_SECRET : String = "unit-test-secret"
const TEST_NOW : Int64 = 1800000000L

///|
/// 三档结果折成串（"expired"/"invalid"/验通后的 fileId），断言就能一律用 assert_eq 而不套 match
fn outcome(token : String, secret : String, now : Int64) -> String {
  verify_token(token, secret, now) catch {
    Expired => "expired"
    Invalid => "invalid"
  }
}

///|
/// 与 python `hmac.new(secret, "42|1800000300", sha256)` → urlsafe_b64encode → 去 '=' 同值。
/// 这条是跨语言锚点：api_check.py 用同一算法本地伪造过期/篡改 token 打服务端，
/// 两侧任一改动破坏了字节级一致性，这里先红而不是等实弹那三条负向一起哑火。
test "HMAC-SHA256 出口与 python 同值" {
  assert_eq(hmac_b64url(TEST_SECRET, "42|1800000300"), "fFILk-AxAHLmbZxPAaNdj1VOko8k87y_lMKp21-c86w")
  assert_eq(
    sign_token("42", TEST_NOW + LINK_TTL, TEST_SECRET),
    Some("42.1800000300.fFILk-AxAHLmbZxPAaNdj1VOko8k87y_lMKp21-c86w"),
  )
}

///|
test "签验闭环回原 id" {
  let token = match sign_token("18703357545723006", TEST_NOW + LINK_TTL, TEST_SECRET) {
    Some(t) => t
    None => ""
  }
  assert_eq(dot_parts(token).length(), 3)
  assert_eq(outcome(token, TEST_SECRET, TEST_NOW), "18703357545723006")
  // 边界：exp 正好等于 now 仍算有效（校验用的是 exp < now）
  let edge = match sign_token("7", TEST_NOW, TEST_SECRET) {
    Some(t) => t
    None => ""
  }
  assert_eq(outcome(edge, TEST_SECRET, TEST_NOW), "7")
}

///|
test "过期判 expired 而不是 invalid（410 与 403 必须分档）" {
  let token = match sign_token("42", TEST_NOW - 10, TEST_SECRET) {
    Some(t) => t
    None => ""
  }
  assert_eq(outcome(token, TEST_SECRET, TEST_NOW), "expired")
}

///|
test "换密钥与改 fileId 都判 invalid" {
  let token = match sign_token("42", TEST_NOW + LINK_TTL, TEST_SECRET) {
    Some(t) => t
    None => ""
  }
  assert_eq(outcome(token, "other-secret", TEST_NOW), "invalid")
  let parts = dot_parts(token)
  let tampered = if parts.length() == 3 {
    "43." + parts[1] + "." + parts[2]
  } else {
    ""
  }
  assert_eq(outcome(tampered, TEST_SECRET, TEST_NOW), "invalid")
  // 签名段被截短（padding 去掉后长度变了）同样判非法，不能"看着像"就放行
  let short_sig = if token.length() > 6 { token[:token.length() - 4].to_owned() } else { "" }
  assert_eq(outcome(short_sig, TEST_SECRET, TEST_NOW), "invalid")
}

///|
test "畸形 token 一律 invalid（403）而不是 expired（410）" {
  let bads : Array[String] = [
    "", "a.b", "123..abc", "..", "123.abc.sig", "123.+300.sig",
    "1.99999999999999999999999.abc", "1.300.abc.def",
  ]
  for bad in bads {
    assert_eq(outcome(bad, TEST_SECRET, TEST_NOW), "invalid")
  }
  // 未来 exp ＋空 fileId：形状畸形，不能因为签名先过就放行
  let odd = "." + (TEST_NOW + LINK_TTL).to_string() + ".x"
  assert_eq(outcome(odd, TEST_SECRET, TEST_NOW), "invalid")
}

///|
test "fileId 段禁空禁点" {
  assert_true(sign_token("123.456", TEST_NOW, TEST_SECRET) is None)
  assert_true(sign_token("", TEST_NOW, TEST_SECRET) is None)
}

///|
test "直链文件名恒带后缀（kkFileView 无后缀直接 500）" {
  assert_eq(preview_link_filename("报告", "docx"), "报告.docx")
  assert_eq(preview_link_filename("报告.docx", "DOCX"), "报告.docx")
  assert_eq(preview_link_filename("", "zip"), "file.zip")
  assert_eq(preview_link_filename("a/b/表格", "xlsx"), "表格.xlsx")
  assert_eq(preview_link_filename("无后缀也无 ext", ""), "无后缀也无 ext")
}

///|
/// 开启态整串逐字比对（含 base 尾斜杠被吃掉、url= 的标准 base64 + 百分号编码、
/// 中文名的 RFC 5987 式转义）——期望值由 python 侧独立算出，不拿生产函数自证
test "开启态出口逐字与 python 一致" {
  let external = preview_external_url(
    "http://192.168.1.160:8012", "http://192.168.1.2:18685/", TEST_SECRET,
    "42", "中文演示.pptx", "pptx", TEST_NOW,
  )
  match external {
    Some(u) => assert_eq(
      u,
      "http://192.168.1.160:8012/onlinePreview?url=aHR0cDovLzE5Mi4xNjguMS4yOjE4Njg1L3N5cy9maWxlSW5mby9wcmV2aWV3LzQyLjE4MDAwMDAzMDAuZkZJTGstQXhBSExtYlp4UEFhTmRqMVZPa284azg3eV9sTUtwMjEtYzg2dy8lRTQlQjglQUQlRTYlOTYlODclRTYlQkMlOTQlRTclQTQlQkEucHB0eA%3D%3D",
    )
    None => fail("三件配置齐了应签出外部预览地址")
  }
}

///|
test "任一配置为空＝关闭：回 None 而不是报错" {
  let args = ["42", "a.docx", "docx"]
  assert_true(
    preview_external_url("", "http://192.168.1.2:18685", TEST_SECRET, args[0], args[1], args[2], TEST_NOW)
    is None,
  )
  assert_true(
    preview_external_url("http://192.168.1.160:8012", "http://192.168.1.2:18685", "", args[0], args[1], args[2], TEST_NOW)
    is None,
  )
  // 空 base＝直链会是相对地址，预览服务回访不到文件，按关闭处理
  assert_true(
    preview_external_url("http://192.168.1.160:8012", "", TEST_SECRET, args[0], args[1], args[2], TEST_NOW)
    is None,
  )
}
