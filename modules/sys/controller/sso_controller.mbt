// 跨系统单点登录（SSO）端点 —— 对齐 Java/Python/PHP/Go/Rust/C# 语义。
// 取票 POST /sys/sso/ticket（需登录、免权限码）；兑换 POST /sys/sso/exchange（公开，票据即一次性身份凭据）。

///|
pub fn sso_policy() -> @guard.RoutePolicy {
  @guard.RoutePolicy::new().exempt("/sys/sso/exchange")
}

///|
async fn sso_send(responder : @mb.Responder, body : Json) -> Unit {
  responder.send_json(body, headers=[("Content-Type", "application/json; charset=utf-8")]) catch {
    _ => ()
  }
}

///|
pub fn[S : @port.TokenStore, P : @port.PermissionProvider, T : @svc.SsoService] register_sso(
  ctx : @mb.ModuleContext,
  svc : T,
  g : @mbguard.Guard[S, P],
  auth : @app.TokenAuth[S, P],
) -> Unit raise {
  // 取票：需登录（guard LoginOnly，未列规则即只验登录），请求体 {target, redirect}
  let ticket_handler : @mb.Handler = async fn(request, responder) {
    let body = @web.json_body(request)
    let target = @core.text_or(body, "target", "")
    let redirect = @core.text_or(body, "redirect", "")
    let user_id = match @mbguard.principal_of(request) {
      Some(p) => @svc.parse_user_id(p.login_id).unwrap_or(0L)
      None => 0L
    }
    let result = svc.issue_ticket(user_id, target, redirect) catch {
      e => {
        sso_send(responder, @core.fail(e.code(), e.message()))
        return
      }
    }
    let data : Json = { "ticket": result.ticket, "url": result.url }
    sso_send(responder, @core.ok_data(data))
  }
  // 兑换：公开端点（ctx.post 直挂不经守卫；sso_policy 同步登记豁免）。
  // 票据验签+防重放+查/建用户在 service；本层只取请求事实并签发本系统会话。
  let exchange_handler : @mb.Handler = async fn(request, responder) {
    let body = @web.json_body(request)
    let ticket = @core.text_or(body, "ticket", "")
    let user = svc.exchange(ticket) catch {
      e => {
        sso_send(responder, @core.fail(e.code(), e.message()))
        return
      }
    }
    let app_code = match request.headers.get("appCode") {
      Some(v) => if v.is_empty() { "platform" } else { v.to_owned() }
      None => "platform"
    }
    let kvs : Array[(String, String)] = [("appCode", app_code)]
    match request.ip() {
      Some(ip) => kvs.push(("ip", ip.to_owned()))
      None => ()
    }
    match request.headers.get("User-Agent") {
      Some(ua) => kvs.push(("ua", ua.to_owned()))
      None => ()
    }
    let extra : Map[String, String] = Map::from_iter(kvs.iter())
    let r = auth.login(user.id.to_string(), device="pc", extra=Some(extra)) catch {
      err => {
        sso_send(responder, @core.fail(99999999, err.message()))
        return
      }
    }
    let data : Json = {
      "token": r.token,
      "refreshToken": r.refresh_token,
      "userId": r.login_id,
    }
    sso_send(responder, @core.ok_data(data))
  }
  ctx.post("/sys/sso/exchange", exchange_handler) catch {
    _ => abort("sso 兑换路由注册失败（路由冲突?）")
  }
  g.post(ctx, "/sys/sso/ticket", ticket_handler)
}
