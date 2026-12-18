// 口令安全强制改密拦截 —— moon 特有落点（报告中记账）：
// moon-token Guard 无拦截器钩子（principal_key 私有、authorize 一次完成鉴权+权限裁决），
// 且 moonback 中间件先于路由匹配执行。选型 = **App 级 moonback Middleware + 会话 extra 标记**，
// 而不是逐路由包装 g.post/get/add（注册面 ~130 处，逐路由包装是机械大 diff 且会二次鉴权）。
// 语义顺序（对齐契约 §5.3.3「超管直通之后、权限码校验之前」的观察语义）：
//   ① PWD_ENABLED!=true → 零开销直通；
//   ② 豁免面（policy.resolve is Public，无主体）→ 直通——与免登录白名单两套分离；
//   ③ 会话 Active 且未过期、extra 带 mustChangePwd/pwdExpired 标记、路径不在 7 条
//      强制改密白名单 → 回 10041023（优先）/10041024 信封，先于权限码校验（middleware
//      先于路由 handler 执行）。
// 超管豁免靠"登录时超管不置标记"保证（compute_pwd_status 超管恒 false/false/null；
// 非密码登录同样不置标记）。404/未匹配路由同样被拦（中间件先于路由匹配）——"已登录态
// 强制改密"语义的合理外延，记档不视为缺陷。

///|
pub fn[S : @port.TokenStore, P] pwd_middleware(
  auth : @app.TokenAuth[S, P],
  /// 豁免面判定（main 用 policy.resolve(path) is Public 注入；与强制改密白名单是两套东西）
  is_exempt : (String) -> Bool,
  pwd_enabled_of : () -> Bool,
) -> @mb.Middleware {
  let f = auth
  let exempt = is_exempt
  let enabled = pwd_enabled_of
  @mb.Middleware(fn(next) {
    async fn(request, responder) {
      if !enabled() {
        next(request, responder)
        return
      }
      let path = request.path.to_owned()
      if exempt(path) {
        next(request, responder)
        return
      }
      let token = @web.token_of(request)
      if token.is_empty() {
        next(request, responder)
        return
      }
      let session = f.read_session(token) catch {
        _ => None
      }
      let alive = match session {
        Some(ss) => ss.status() is @port.Active && ss.expire_at() > @port.now_ms()
        None => false
      }
      if !alive {
        next(request, responder)
        return
      }
      let ss = match session {
        Some(s) => s
        None => {
          next(request, responder)
          return
        }
      }
      let must_change = ss.extra(@core.MARK_MUST_CHANGE).unwrap_or("") == "true"
      let expired = ss.extra(@core.MARK_EXPIRED).unwrap_or("") == "true"
      if (must_change || expired) && !@core.is_change_allowed_path(path) {
        let code = if must_change { @core.CODE_MUST_CHANGE } else { @core.CODE_EXPIRED }
        let msg = if must_change { @core.MSG_MUST_CHANGE } else { @core.MSG_EXPIRED }
        responder.send_json(
          @core.fail(code, msg),
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
        return
      }
      next(request, responder)
    }
  })
}
