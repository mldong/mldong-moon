// 匿名静态直链的路由分类与判决守卫（hub 案卷 2026-12-21 §4.2 MoonBit 行的穷尽守卫）。
// 与 fileinfo_route_policy_wbtest.mbt 同一族、方向相反：那份钉"哪些端点**不**能免登录"，
// 这份钉"静态键**必须**免登录，且豁免面不得外溢到 /sys/*"。
// by_convention=false 下"没登记就只验登录"是兜底语义，不能拿它当分类依据——
// 豁免串与路由串都由 STATIC_URL_PREFIX 单点派生，本文件把派生结果钉回字面量。

///|
/// 供数探针：只数次数、恒回空权限（与 FP/CFG 两套同法，名字各自带前缀避免撞车）
priv struct StProbe {
  mut calls : Int
}

///|
let st_probe : StProbe = { calls: 0 }

///|
priv struct StEmptyPerms {}

///|
impl @port.PermissionProvider for StEmptyPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  st_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for StEmptyPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  st_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for StEmptyPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  st_probe.calls += 1
  false
}

///|
/// 与 main 同口径：模块聚合是 merge 各片段后关推导（by_convention=false）再判
fn st_merged() -> @guard.RoutePolicy {
  let p = @web.merge_policy(fileinfo_policy(), static_policy())
  p.by_convention = false
  p
}

///|
/// 假请求：只喂两个闭包（取路径、取头）——moonback Request 包外造不出，判决层这够用
fn st_req(path : String, token : String?) -> @guard.RequestFns {
  let fns : @guard.RequestFns = {
    path: fn() { path },
    header: fn(name) { if name == "Authorization" { token } else { None } },
  }
  fns
}

///|
/// 静态键样本（`sys_file_info.url` 去前缀后的形状 + 案卷预留的 site 命名空间）
fn static_keys() -> Array[String] {
  [
    "/uploadfiles/202612/1850000000000000001.png",
    "/uploadfiles/site/202612/1850000000000000002.ico",
    "/uploadfiles/202612/中文名.txt",
    "/uploadfiles/202612/a/b/c.png",
    "/uploadfiles",
  ]
}

///|
/// 前缀外样本：字面相近但不是静态面（豁免不得放大）
fn non_static_paths() -> Array[String] {
  [
    "/upload",
    "/uploadfilesX",
    "/Uploadfiles/202612/1.png",
    "/api/uploadfiles/202612/1.png",
    "/sys/uploadfiles/202612/1.png",
    "/sys/fileInfo/download",
    "/sys/config/public",
  ]
}

///|
test "SR1 静态片段形状钉死：0 条 rule + 唯一 exempt=/uploadfiles/**" {
  // 前缀是唯一字面量来源：路由串与豁免串都从它派生，改这里＝同时改两处
  assert_eq(STATIC_URL_PREFIX, "/uploadfiles")
  let p = static_policy()
  assert_eq(p.rule_count(), 0, msg="静态面不挂权限码")
  assert_eq(p.exempt.length(), 1, msg="静态片段只该有一条豁免")
  assert_eq(p.exempt[0], "/uploadfiles/**")
}

///|
test "SR2 分类逐条对齐：静态键 Public，/sys/* 与近似前缀一律不吃豁免" {
  let pol = st_merged()
  for k in static_keys() {
    assert_true(pol.resolve(k) is @guard.Public, msg="\{k} 应免登录")
  }
  for k in non_static_paths() {
    assert_false(pol.resolve(k) is @guard.Public, msg="\{k} 不得被 /uploadfiles/** 吞掉")
  }
  // fileinfo 三类口径零变化（静态豁免并入后）：权限码仍挂码、仅登录仍验登录
  for p in fileinfo_login_only_paths() {
    assert_true(pol.resolve(p) is @guard.LoginOnly, msg="\{p} 应仍是仅登录")
  }
  for k, v in {
    "/sys/fileInfo/remove": "sys:fileInfo:remove",
    "/sys/fileInfo/detail": "sys:fileInfo:detail",
    "/sys/fileInfo/page": "sys:fileInfo:page",
  } {
    match pol.resolve(k) {
      @guard.Guarded(rule) => assert_eq(rule.perms, [v])
      _ => fail("\{k} 应挂权限码 \{v}")
    }
  }
  assert_true(pol.resolve("/sys/fileInfo/preview/42.1.sig/中文.pdf") is @guard.Public)
  assert_true(pol.resolve("/sys/fileInfo/previewLink") is @guard.LoginOnly)
}

///|
/// 判决层：静态键匿名一律放行且**零主体**（豁免面没有主体，别拿 None 当未登录用）；
/// 同一请求在没有登记豁免的策略下必须 NotLogin——这条对照证明"豁免登记"是承重的，
/// 漏登记不会靠兜底语义悄悄变绿。
async test "SR3 判决层：匿名零主体零供数放行，漏登记即 NotLogin" {
  let auth = @app.TokenAuth::new(
    "wb-st",
    @app.TokenConfig::default(),
    @mem.MemoryStore::new("wb-st"),
    StEmptyPerms::{},
    @style.opaque_style(),
  )
  let pol = st_merged()
  let token = auth.login("u1", device="pc").token
  for k in [
    "/uploadfiles/202612/1850000000000000001.png",
    "/uploadfiles/site/202612/1850000000000000002.ico",
  ] {
    st_probe.calls = 0
    match @mbguard.decide(auth, pol, st_req(k, None)) {
      Some(principal) => fail("\{k} 豁免面不该有主体，得到 \{principal.login_id}")
      None => ()
    }
    // 命中豁免＝连会话都不问（"匿名可读"必须是零 IO 的放行，不是查不到人后的兜底）
    assert_eq(st_probe.calls, 0, msg="\{k} 命中豁免面不得问业务供数")
    // 带着 token 打同一条路也一样：Public 分支不吃 token，主体仍为 None
    match @mbguard.decide(auth, pol, st_req(k, Some(token))) {
      Some(_) => fail("\{k} 豁免面即使带 token 也不该有主体")
      None => ()
    }
  }
  // 探针是活的（否则上面那句"零供数"可以是假绿）：仅登录端点带同一 token 会问到业务
  st_probe.calls = 0
  match @mbguard.decide(auth, pol, st_req("/sys/fileInfo/download", Some(token))) {
    Some(principal) => assert_eq(principal.login_id, "u1")
    None => fail("/sys/fileInfo/download 应有主体")
  }
  assert_true(st_probe.calls > 0, msg="登录判定应取过业务供数")
  // 反向对照：同一路径在只有 fileinfo 片段的策略下（＝漏登记）匿名必被拒
  let bare = fileinfo_policy()
  bare.by_convention = false
  assert_eq(bare.rules.length(), 3, msg="对照策略只带 fileinfo 三条 rule")
  assert_eq(bare.exempt.length(), 1, msg="对照策略不得含静态豁免")
  let denied = try {
    let _ = @mbguard.decide(
      auth,
      bare,
      st_req("/uploadfiles/202612/1850000000000000001.png", None),
    )
    "放行"
  } catch {
    err => err.message()
  }
  assert_eq(denied, "not login: AbsentToken", msg="漏登记豁免时静态键必须被拒")
}

///|
/// 注册腿（不碰网络）：把 `STATIC_URL_PREFIX + "/*rest"` 真挂进 moonback 的构造期路由表——
/// catch-all 形状被路由接受、`Guard::get` 不 raise，就这一件事（`App::App` 只跑模块闭包，
/// 不 bind 端口）。请求级的取流判据在 e2e/matrix_file.py 的 G 组（要真起服务）。
async test "SR4 注册腿：静态路由能挂进 moonback 路由表" {
  let auth = @app.TokenAuth::new(
    "wb-st-route",
    @app.TokenConfig::default(),
    @mem.MemoryStore::new("wb-st-route"),
    StEmptyPerms::{},
    @style.opaque_style(),
  )
  let g = @mbguard.Guard::new(auth, st_merged()).with_on_error(@web.on_error)
  let app = @mb.App::App(
    @mb.Module(fn(ctx) {
      try {
        register_static_files(ctx, "wb-static-root", g)
      } catch {
        e => abort("静态路由注册失败: \{e}")
      }
    }),
  )
  app.close()
}
