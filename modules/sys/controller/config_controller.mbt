// sys_config 控制器 —— 手写薄端点（校验在 dto、业务在 service、响应工具在 core）
// 〔cmd/gen 生成，可手改；重生成会覆盖本文件〕

///|
/// 权限码片段——与端点同文件声明；全部显式 rule（推导兜底已被 main 关闭）
pub fn config_policy() -> @guard.RoutePolicy {
  // 二次开发：public 端点走豁免面（片段自带 exempt，module 聚合时 merge_policy 搬运）
  @guard.RoutePolicy::new()
    .exempt("/sys/config/public")
    .rule(@guard.RouteRule::make("/sys/config/save", ["sys:config:save"]))
    .rule(@guard.RouteRule::make("/sys/config/remove", ["sys:config:remove"]))
    .rule(@guard.RouteRule::make("/sys/config/update", ["sys:config:update"]))
    .rule(@guard.RouteRule::make("/sys/config/detail", ["sys:config:detail"]))
    .rule(@guard.RouteRule::make("/sys/config/page", ["sys:config:page"]))
}

///|
/// 单配置端点仅登录清单（UC-0117）：与 fileinfo_login_only_paths() 同口径——
/// main 已 by_convention=false，未列 rule / 未 exempt 的端点 resolve 即 LoginOnly。
/// `/sys/config/singleDetail`、`/sys/config/singleUpdate` 不挂静态权限码、不豁免
/// （匿名由 Guard 返 99990403），判权在方法内按 code 派生 `sys:config:{slug}` 完成；
/// 显式登记供路由分类穷尽守卫（config_route_policy_wbtest.mbt）逐条钉死。
pub fn config_login_only_paths() -> Array[String] {
  ["/sys/config/singleDetail", "/sys/config/singleUpdate"]
}

///|
/// 配置编码格式（与 Java ConfigController.CONFIG_CODE_PATTERN 同位）：`^[A-Z][A-Z0-9_]*$`。
/// 本栈无 regex 依赖，逐字符手写：首字符必须大写字母，其余仅大写字母/数字/下划线。
pub fn config_code_valid(code : String) -> Bool {
  if code.is_empty() {
    return false
  }
  let mut first = true
  for ch in code {
    let ok = if first {
      ch >= 'A' && ch <= 'Z'
    } else {
      (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_'
    }
    if !ok {
      return false
    }
    first = false
  }
  true
}

///|
/// 配置编码 → slug：小写后 `_` → `-`（全量替换，对齐 Java `String.replace('_','-')`；
/// 前后端共享约定，见 hub 案卷 UC-0117 §4.1。注意 String::replace 只换首个，必须 replace_all）
pub fn config_code_slug(code : String) -> String {
  code.to_lower().replace_all(old="_", new="-")
}

///|
/// 单配置动态权限码：`sys:config:{slug}`
pub fn config_single_perm_code(code : String) -> String {
  "sys:config:" + config_code_slug(code)
}

///|
/// 单配置端点判权（对齐 lowcode require_lowcode_perm 写法）：
/// 登录态由 Guard 保证（匿名 99990403 到不了这里）→ code 格式校验（99999999）→
/// 超管放行；非超管按 code 派生 `sys:config:{slug}`，在用户权限码集合（appCode 取请求域）
/// 里查命中，否则 99990406。权限码随入参动态变化，Guard 静态策略表达不了，只能方法内判。
async fn[R : @svc.RbacService] require_config_single_perm(
  rbac : R,
  request : @mb.Request,
  code : String,
) -> Unit raise @core.MldongError {
  if !config_code_valid(code) {
    raise @core.MldongError::InvalidParam("配置编码格式不正确")
  }
  let ctx = @web.ctx_of(request)
  let p = match @mbguard.principal_of(request) {
    Some(p) => p
    None => raise @core.MldongError::NotFound("会话无主体")
  }
  if p.super_admin {
    return
  }
  let uid = match @svc.parse_user_id(p.login_id) {
    Some(id) => id
    None => raise @core.MldongError::NotFound("登录主体非法: \{p.login_id}")
  }
  let held = rbac.perm_codes(uid, ctx.resolve_app_code(None))
  let perm = config_single_perm_code(code)
  let mut hit = false
  for h in held {
    if h == perm {
      hit = true
    }
  }
  if !hit {
    raise @core.MldongError::NoPermission("no permission: \{perm}")
  }
}

///|
pub fn[S : @port.TokenStore, P : @port.PermissionProvider, T : @svc.ConfigService, R : @svc.RbacService] register_config(
  ctx : @mb.ModuleContext,
  svc : T,
  rbac : R,
  g : @mbguard.Guard[S, P],
  /// 公开配置取数闭包（module 接线到 config dao，controller 零 dao 依赖）——二次开发
  list_public : async () -> Array[@entity.Config] raise @core.MldongError,
) -> Unit raise {
  let save_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let id = svc.save(ctx, @dto.config_parse_save(@web.json_body(request)))
    @core.ok_data(Json::string(id.to_string()))
  })
  let remove_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    svc.remove_by_ids(ctx, @core.get_ids(@web.json_body(request)))
    @core.ok_empty()
  })
  let update_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    svc.update(ctx, @dto.config_parse_update(@web.json_body(request)))
    @core.ok_empty()
  })
  let detail_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let id : Int64 = match @core.get_i64(@web.json_body(request), "id") {
      Some(n) => n
      None => 0L
    }
    @core.ok_data(@dto.config_json(svc.find_by_id(ctx, id)))
  })
  let page_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let req = @dto.config_parse_page(@web.json_body(request))
    let (total, rows) = svc.page(ctx, req)
    let arr : Array[Json] = []
    for row in rows {
      arr.push(@dto.config_json(row))
    }
    @core.ok_page(req.page_num, req.page_size, total, arr)
  })
  // ── 单配置动态菜单两端点（UC-0117，对齐 Java ConfigController 同位）──
  // 路由层仅登录（main 已关推导；两条路径在 config_login_only_paths() 显式登记），
  // 不挂 sys:config:* 静态码、不豁免（匿名 Guard 返 99990403）；
  // 方法内先校验 code 格式，再按 `sys:config:{slug}` 判权（超管豁免）。
  let single_detail_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let req = @dto.config_parse_single_detail(@web.json_body(request))
    require_config_single_perm(rbac, request, req.code)
    @core.ok_data(@dto.config_json(svc.find_by_code(ctx, req.code)))
  })
  let single_update_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let req = @dto.config_parse_single_update(@web.json_body(request))
    require_config_single_perm(rbac, request, req.code)
    svc.update_single_content(ctx, req.code, req.content)
    @core.ok_empty()
  })
  g.post(ctx, "/sys/config/save", save_handler)
  g.post(ctx, "/sys/config/remove", remove_handler)
  g.post(ctx, "/sys/config/update", update_handler)
  g.post(ctx, "/sys/config/detail", detail_handler)
  g.post(ctx, "/sys/config/page", page_handler)
  g.post(ctx, "/sys/config/singleDetail", single_detail_handler)
  g.post(ctx, "/sys/config/singleUpdate", single_update_handler)
  // 公开配置（boot2 /sys/config/public @SaIgnore 同位）：PUBLIC 前缀且启用的 {code: content} map，
  // 登录页/版权等免登录读——豁免面路由（ctx.post 不经守卫，取数闭包由 module 接线）——二次开发
  let public_handler : @mb.Handler = @web.wrap(async fn(_request) -> Json raise @core.MldongError {
    let m : Map[String, Json] = Map([], capacity=0)
    for c in list_public() {
      let _ = m.set(c.code, Json::string(match c.content {
        Some(v) => v
        None => ""
      }))
    }
    @core.ok_data(Json::object(m))
  })
  ctx.post("/sys/config/public", public_handler)
}
