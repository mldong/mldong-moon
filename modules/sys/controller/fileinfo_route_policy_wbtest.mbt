// 通用文件端点路由分类穷尽守卫（2026-12-20 直传立案 §3.4 的 moon 落点）。
// by_convention=false 下未列 rule/未 exempt 的端点 resolve 即 LoginOnly——那是兜底语义，
// 不能拿它当分类依据：三条直传新端点必须显式登记进 fileinfo_login_only_paths()；
// 且"仅登录"要钉到判决层：匿名一律 NotLogin、普通登录用户（零权限码）不被 99990406 拦。
// 与 GoFrame api/fileInfo/file_info_auth_meta_test.go 同套：三类清单 + 逐条分类 + 反向守卫。

///|
/// 供数探针：只数次数、恒回空权限——"普通登录用户"的权限面就是零码
priv struct FpProbe {
  mut calls : Int
}

///|
let fp_probe : FpProbe = { calls: 0 }

///|
priv struct EmptyPerms {}

///|
impl @port.PermissionProvider for EmptyPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  fp_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for EmptyPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  fp_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for EmptyPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  fp_probe.calls += 1
  false
}

///|
/// 与 main 同口径：合并后关推导（by_convention=false）再判
fn wb_fileinfo_policy() -> @guard.RoutePolicy {
  let p = fileinfo_policy()
  p.by_convention = false
  p
}

///|
/// 假请求：只喂两个闭包（取路径、取头）——moonback Request 包外造不出，判决层这够用
fn fp_req(path : String, token : String?) -> @guard.RequestFns {
  let fns : @guard.RequestFns = {
    path: fn() { path },
    header: fn(name) { if name == "Authorization" { token } else { None } },
  }
  fns
}

///|
/// 权限码端点（policy rule 里的三条；不得豁免、不得进仅登录清单）
fn perm_code_paths() -> Map[String, String] {
  {
    "/sys/fileInfo/remove": "sys:fileInfo:remove",
    "/sys/fileInfo/detail": "sys:fileInfo:detail",
    "/sys/fileInfo/page": "sys:fileInfo:page",
  }
}

///|
/// 免登录端点（唯一的第三类：凭证就是签名 token）
fn anonymous_paths() -> Array[String] {
  ["/sys/fileInfo/preview/:token/:filename"]
}

///|
/// 造一枚 {size: v} 的 Json（测试数据；负数/布尔这种 JSON 糖不吃的字面量走这里）
fn size_json(v : Json) -> Json {
  let entries : Map[String, Json] = Map([])
  entries["size"] = v
  Json::object(entries)
}

///|
test "FP1 直传三端点已显式登记进仅登录清单（不得靠 by_convention 兜底）" {
  let paths = fileinfo_login_only_paths()
  for p in [
    "/sys/fileInfo/initiateDirectUpload",
    "/sys/fileInfo/completeDirectUpload",
    "/sys/fileInfo/abortDirectUpload",
  ] {
    assert_true(paths.contains(p), msg="\{p} 缺登记进 fileinfo_login_only_paths()")
  }
  // 整份清单＝11 条（现役全集；新增/摘除端点必须同步这里，守卫才是有齿的）
  assert_eq(paths.length(), 11)
  // 仅登录清单不得混进权限码端点（那三条有 rule 管）
  for k, _ in perm_code_paths() {
    assert_false(paths.contains(k), msg="\{k} 是权限码端点，不得进仅登录清单")
  }
}

///|
test "FP2 路由分类逐条对齐：仅登录 → LoginOnly，权限码 → Guarded，取流 → Public" {
  let pol = wb_fileinfo_policy()
  // policy 形状钉死：三条 rule + 一条 exempt，多一条少一条都是漂移
  assert_eq(pol.rule_count(), 3)
  assert_eq(pol.exempt.length(), 1)
  assert_eq(pol.exempt[0], "/sys/fileInfo/preview/**")
  for p in fileinfo_login_only_paths() {
    assert_true(pol.resolve(p) is @guard.LoginOnly, msg="\{p} 应为仅登录")
    assert_false(pol.resolve(p) is @guard.Public, msg="\{p} 不得被豁免面吞掉")
  }
  for k, v in perm_code_paths() {
    match pol.resolve(k) {
      @guard.Guarded(rule) => assert_eq(rule.perms, [v])
      _ => fail("\{k} 应挂权限码 \{v}")
    }
  }
  for p in anonymous_paths() {
    assert_true(pol.resolve(p) is @guard.Public, msg="\{p} 应免登录")
  }
  // 反向：previewLink 与 preview/** 同前缀，但它是仅登录——豁免不得放大
  assert_true(pol.resolve("/sys/fileInfo/previewLink") is @guard.LoginOnly)
  assert_true(pol.resolve("/sys/fileInfo/preview/42.1.sig/中文.pdf") is @guard.Public)
}

///|
/// 判决层：直传三端点匿名一律 NotLogin（≠ 放行），普通登录用户（零权限码）
/// 放行进业务且不问业务供数——零 99990406 的证据；对照权限码端点必须问业务并拒绝
async test "FP3 判决层：匿名拒绝，普通登录用户放行且不问业务" {
  let auth = @app.TokenAuth::new(
    "wb-fp",
    @app.TokenConfig::default(),
    @mem.MemoryStore::new("wb-fp"),
    EmptyPerms::{},
    @style.opaque_style(),
  )
  let pol = wb_fileinfo_policy()
  let token = auth.login("u1", device="pc").token
  fp_probe.calls = 0
  for p in [
    "/sys/fileInfo/initiateDirectUpload",
    "/sys/fileInfo/completeDirectUpload",
    "/sys/fileInfo/abortDirectUpload",
  ] {
    let anon = try {
      let _ = @mbguard.decide(auth, pol, fp_req(p, None))
      "放行"
    } catch {
      err => err.message()
    }
    assert_eq(anon, "not login: AbsentToken", msg="\{p} 匿名请求必须被拒")
    match @mbguard.decide(auth, pol, fp_req(p, Some(token))) {
      None => fail("\{p} 已登录应有主体")
      Some(principal) => assert_eq(principal.login_id, "u1")
    }
  }
  // 普通登录用户（零权限码）通过三端点＝不被 99990406 拦；判决层取过一次登录快照即可
  assert_true(fp_probe.calls > 0, msg="登录判定应取过业务供数")
  // 对照：权限码端点对零码用户必须问业务并拒绝（判权链是活的）
  let denied = try {
    let _ = @mbguard.decide(auth, pol, fp_req("/sys/fileInfo/page", Some(token)))
    "放行"
  } catch {
    err => err.message()
  }
  assert_eq(denied, "no permission: sys:fileInfo:page")
}

///|
/// 直传入参闸：originalFilename/contentType/size/objectType（§3.1 校验面，统一 99999999）
test "FP4 直传入参闸：originalFilename/contentType/size/objectType" {
  assert_eq(direct_filename_of({ "originalFilename": " a.apk " }), "a.apk")
  let empty_name = try {
    let _ = direct_filename_of({ "originalFilename": "  " })
    "放行"
  } catch {
    e => e.message()
  }
  assert_eq(empty_name, "请输入originalFilename")
  assert_eq(direct_content_type_of({ "contentType": "text/plain" }), "text/plain")
  assert_eq(direct_content_type_of({ "contentType": "  " }), "application/octet-stream")
  assert_eq(direct_content_type_of({}), "application/octet-stream")
  // 数字与数字字符串双形态（非负整数）
  assert_eq(direct_size_of({ "size": 346030080 }), 346030080L)
  assert_eq(direct_size_of({ "size": "346030080" }), 346030080L)
  assert_eq(direct_size_of({ "size": "0" }), 0L)
  assert_eq(direct_size_of({ "size": 0 }), 0L)
  // 缺失/空串「请输入size」
  let missing = try {
    let _ = direct_size_of({})
    "放行"
  } catch {
    e => e.message()
  }
  assert_eq(missing, "请输入size")
  let empty_str = try {
    let _ = direct_size_of({ "size": "" })
    "放行"
  } catch {
    e => e.message()
  }
  assert_eq(empty_str, "请输入size")
  // 非整数/负数/非数值一律「size 非法，必须为非负整数」
  let bad_sizes : Array[Json] = [
    { "size": "abc" },
    { "size": "-1" },
    { "size": "3.5" },
  ]
  for bad in bad_sizes {
    let got = try {
      let _ = direct_size_of(bad)
      "放行"
    } catch {
      e => e.message()
    }
    assert_eq(got, "size 非法，必须为非负整数")
  }
  // 负数/布尔等非整数形态（JSON 糖不吃负数与布尔字面量，走 size_json 显式构造）
  for bad in [size_json(Json::number(-1.0)), size_json(Json::boolean(true))] {
    let got = try {
      let _ = direct_size_of(bad)
      "放行"
    } catch {
      e => e.message()
    }
    assert_eq(got, "size 非法，必须为非负整数")
  }
  // objectType 沿用既有 normalize 逻辑：空回落 default、trim 后回落、非法拒绝（不静默清洗）
  assert_eq(normalize_object_type(""), "default")
  assert_eq(normalize_object_type("  default  "), "default")
  let bad_type = try {
    let _ = normalize_object_type("a/../b")
    "放行"
  } catch {
    e => e.message()
  }
  assert_true(bad_type.has_prefix("objectType 非法"))
  for bad in ["Avatar", "a.b"] {
    let got = try {
      let _ = normalize_object_type(bad)
      "放行"
    } catch {
      e => e.message()
    }
    assert_true(got.has_prefix("objectType 非法"), msg="\{bad} 应被拒")
  }
}

///|
/// 凭证响应固定八键：headers/fields 恒为对象，空表序列化 {}，且无任何密钥形态字段
test "FP5 凭证响应固定八键：空表序列化 {} 且无密钥泄漏" {
  let cred : @svc.DirectUploadCredential = {
    upload_method: "PUT",
    upload_url: "https://storage.example.com/bucket/202612/1850000000000000000.apk?X-Amz-Signature=test",
    upload_headers: { "Content-Type": "application/vnd.android.package-archive" },
    upload_fields: Map([]),
    file_field_name: "file",
    expires_in: 900,
  }
  let initiated : @svc.DirectUploadInitiated = {
    file_info_id: 1850000000000000000L,
    object_key: "202612/1850000000000000000.apk",
    credential: cred,
  }
  let out = direct_credential_json(initiated)
  match out {
    {
      "fileInfoId": String(fid),
      "objectKey": String(key),
      "uploadMethod": String(m),
      "uploadUrl": String(url),
      "uploadHeaders": { "Content-Type": String(ct), .. },
      "uploadFields": fields,
      "fileFieldName": String(ffn),
      "expiresIn": Number(exp, ..),
      ..,
    } => {
      assert_eq(fid, "1850000000000000000")
      assert_eq(key, "202612/1850000000000000000.apk")
      assert_eq(m, "PUT")
      assert_true(url.contains("X-Amz-Signature="))
      assert_eq(ct, "application/vnd.android.package-archive")
      assert_eq(ffn, "file")
      assert_eq(exp.to_int(), 900)
      // 空表序列化必须是对象 {} 而不是 null
      assert_true(fields is Object(_), msg="uploadFields 空表应为 {}")
      // 响应面不得出现任何可复用密钥形态
      let text = out.stringify().to_lower()
      for banned in ["authorization", "secretkey", "accesskey"] {
        assert_false(text.contains(banned), msg="响应含禁用字段 \{banned}: \{text}")
      }
    }
    _ => fail("凭证响应形状不齐")
  }
}
