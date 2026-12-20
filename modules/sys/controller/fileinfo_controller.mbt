// sys_file_info 控制器 —— 手写薄端点（校验在 dto、业务在 service、响应工具在 core）
// 〔cmd/gen 生成，可手改；重生成会覆盖本文件〕
// ⚠ /sys/fileInfo/save、/sys/fileInfo/update 两条元数据直写入口已摘除（2026-12-05，与
//   fastapi/flask/django/nestjs 同形）：url/path/attr 是存储坐标，直写等于把落盘位置交给
//   调用方；台账行只由 upload / initiateMultipartUpload / completeMultipartUpload 写。
//   gen 模板（cmd/gen/main/render.mbt）对任意表都产 save/update 这两条，模板不动——别的表要，
//   所以对本表重跑 gen 会把它们带回来，需照本注释手工再摘一次。

///|
/// 权限码片段——与端点同文件声明；全部显式 rule（推导兜底已被 main 关闭）
pub fn fileinfo_policy() -> @guard.RoutePolicy {
  @guard.RoutePolicy::new()
    .rule(@guard.RouteRule::make("/sys/fileInfo/remove", ["sys:fileInfo:remove"]))
    .rule(@guard.RouteRule::make("/sys/fileInfo/detail", ["sys:fileInfo:detail"]))
    .rule(@guard.RouteRule::make("/sys/fileInfo/page", ["sys:fileInfo:page"]))
    // 外部预览取流端免登录（2026-12-05 案卷 §3.2）：kkFileView 服务端回源不带会话，
    // 凭证就是签名 token。`/**` 只吃 preview/ 下面的段，previewLink（需登录）不受影响。
    .exempt("/sys/fileInfo/preview/**")
}

///|
/// 仅登录态文件口清单（2026-12-20 直传立案 §3.4）：与 upload 同档＝**不挂权限码、不豁免**。
/// main 已 `by_convention=false`，未列 rule / 未 exempt 的端点 resolve 即 LoginOnly——
/// 但"未覆盖即登录"是兜底语义，不能拿它当分类依据：三条直传新端点在这里**显式登记**，
/// 新增 /sys/fileInfo 路由必须落进本清单 / perm_code 三类 rule / preview 豁免三处之一，
/// 漏登记由路由分类穷尽守卫（fileinfo_route_policy_wbtest.mbt）拦红。
pub fn fileinfo_login_only_paths() -> Array[String] {
  [
    "/sys/fileInfo/upload",
    "/sys/fileInfo/download",
    "/sys/fileInfo/getFileInfoByIds",
    "/sys/fileInfo/initiateMultipartUpload",
    "/sys/fileInfo/uploadPart",
    "/sys/fileInfo/completeMultipartUpload",
    "/sys/fileInfo/abortMultipartUpload",
    "/sys/fileInfo/previewLink",
    "/sys/fileInfo/initiateDirectUpload",
    "/sys/fileInfo/completeDirectUpload",
    "/sys/fileInfo/abortDirectUpload",
  ]
}

///|
pub fn[S : @port.TokenStore, P : @port.PermissionProvider, T : @svc.FileInfoService] register_fileinfo(
  ctx : @mb.ModuleContext,
  svc : T,
  g : @mbguard.Guard[S, P],
  /// 系统参数读链（env 优先 → sys_config → 默认空串）：holder 经模块装配闭包注入，
  /// 控制器不依赖 holder 类型（login_controller 的 captcha_flag_of 同一姿势）
  config_of : (String) -> String,
) -> Unit raise {
  let remove_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    svc.remove_by_ids(ctx, @core.get_ids(@web.json_body(request)))
    @core.ok_empty()
  })
  let detail_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let id : Int64 = match @core.get_i64(@web.json_body(request), "id") {
      Some(n) => n
      None => 0L
    }
    let ctx = @web.ctx_of(request)
    @core.ok_data(@dto.fileinfo_json(svc.find_by_id(ctx, id)))
  })
  let page_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let req = @dto.fileinfo_parse_page(@web.json_body(request))
    let (total, rows) = svc.page(ctx, req)
    let arr : Array[Json] = []
    for row in rows {
      arr.push(@dto.fileinfo_json(row))
    }
    @core.ok_page(req.page_num, req.page_size, total, arr)
  })
  g.post(ctx, "/sys/fileInfo/remove", remove_handler)
  g.post(ctx, "/sys/fileInfo/detail", detail_handler)
  // 上传（multipart/form-data：boot2 MultipartFile 同位；x-file-storage local-plus 的
  // moon 简化——本地盘直写，url 形 /uploadfiles/yyyyMM/objectId.ext）
  let upload_handler : @mb.Handler = async fn(request, responder) {
    let ctx = @web.ctx_of(request)
    let raw = request.body.binary() catch {
      _ => Bytes::from_array([])
    }
    try {
      let content_type = header_of(request, "Content-Type")
      let parts = multipart_parts(raw, content_type)
      let (filename, content, part_type) = match file_part_of(parts) {
        Some(p) => (p.filename, p.content, p.content_type)
        None => {
          responder.send_json(
            @core.fail(99999999, "multipart/form-data 文件域缺失"),
            headers=[("Content-Type", "application/json; charset=utf-8")],
          ) catch {
            _ => ()
          }
          return
        }
      }
      // objectType 契约上是**表单字段**（runner / vben5 同形）；query 形态是本栈历史入口，留作兜底。
      // 闸在 svc 调用之前：越界值一律 99999999 回信封，既不建目录也不落台账行
      let form_type = field_text(parts, "objectType")
      let query_type = query_of(request, "objectType")
      let object_type =
        normalize_object_type(if form_type.is_empty() { query_type } else { form_type })
      let row = svc.upload_file(ctx, filename, content, part_type, object_type)
      let body : Json = {
        // boot2 返回 {fullUrl, url, fileInfoId}：fullUrl 无域名配置时与 url 同值
        "url": Json::string(row.url),
        "fullUrl": Json::string(row.url),
        "fileInfoId": Json::string(row.id.to_string()),
      }
      responder.send_json(
        @core.ok_data(body),
        headers=[("Content-Type", "application/json; charset=utf-8")],
      ) catch {
        _ => ()
      }
    } catch {
      e => {
        responder.send_json(
          { "code": e.code(), "msg": e.message(), "data": Json::null() },
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
      }
    }
  }
  // 受控下载（2026-12-04 案卷 §4）：与 upload 同形＝仅登录、无权限码（未列进 policy()）；
  // fileInfoId 或 fileKey 二选一，bizType/bizId 只透传不消费。
  // 响应面是二进制流，不能走 @web.wrap 的 JSON 信封 ⇒ 直写 responder（与 upload 同款手兜信封）。
  let download_handler : @mb.Handler = async fn(request, responder) {
    let ctx = @web.ctx_of(request)
    let mut headers_out = false
    try {
      let body = @web.json_body(request)
      let id = match @core.get_i64(body, "fileInfoId") {
        Some(v) => v
        None => 0L
      }
      let (object_key, filename, content_type) = svc.download_target(
        ctx,
        id,
        @core.text_or(body, "fileKey", ""),
      )
      let ct = if content_type.is_empty() { "application/octet-stream" } else { content_type }
      // 先取第一块再发头：对象不存在/越界必须回统一信封，不能先把 200 + 文件头写出去
      // （laravel readStream→null、goframe Download 开流成功后才写头，同一口径）
      let mut chunk = svc.read_object(ctx, object_key, 0L, DOWNLOAD_CHUNK)
      // respond/write/flush 都自带写侧错误档（moonback 的 Responder 方法是 raise 的，
      // pkg.generated.mbti 不显式标效果）⇒ 全部就地吃掉，外层 catch 才绑得到 MldongError
      let writer = responder.respond(
        status=200,
        headers=[
          ("Content-Type", ct),
          ("Content-Disposition", content_disposition(filename)),
        ],
      ) catch {
        // 头都发不出去＝传输故障，不是"文件不存在"（别把连接问题报成业务档）
        _ => raise @core.MldongError::Internal("下载响应写出失败")
      }
      headers_out = true
      // 分块搬运：一块 64KB，取到短块即结束——整对象进内存正是这条通道要避免的事
      let mut offset = chunk.length().to_int64()
      let mut more = true
      while more {
        let n = chunk.length()
        if n > 0 {
          // 写不动＝客户端断开，这边除了收尾没有可挽回的动作，错误不外抛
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
          chunk = svc.read_object(ctx, object_key, offset, DOWNLOAD_CHUNK)
          offset = offset + n.to_int64()
        }
      }
    } catch {
      e => {
        // 头已发出＝这题只能断流，再写信封会把 JSON 拼进文件体里（客户端拿到脏字节）；
        // 头没发出＝按统一失败出口回信封，与 @web.wrap 同档
        if !headers_out {
          responder.send_json(
            { "code": e.code(), "msg": e.message(), "data": Json::null() },
            headers=[("Content-Type", "application/json; charset=utf-8")],
          ) catch {
            _ => ()
          }
        }
      }
    }
  }
  // 前端文件列表回查（fileInfoIds 逗号分隔串）
  let by_ids_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let raw = @core.text_or(@web.json_body(request), "fileInfoIds", "")
    let ids = @core.get_i64_array(@web.json_body(request), "fileInfoIds")
    // runner 传逗号分隔串（get_i64_array 只吃数组）——手工切串兼容双形态
    let list = if raw.contains(",") || (raw != "" && ids.is_empty()) {
      let arr : Array[Int64] = []
      for part in raw.split(",") {
        let piece = part.trim().to_owned()
        if piece.is_empty() {
          continue
        }
        try {
          arr.push(@string.parse_int64(piece))
        } catch {
          _ => ()
        }
      }
      arr
    } else {
      ids
    }
    @core.ok_data(Json::array(svc.list_ant_by_ids(ctx, list)))
  })
  // ── 分片上传四件套（契约 UC-0604/0605）──
  // 鉴权面与参考实现一致：boot2 那四条只有 @PostMapping、fastapi 也没有 @SaCheckPermission，
  // 即**仅登录、无权限码**——main 已关推导，未列进 policy 的端点正好就是这个档位。
  let initiate_multipart_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let body = @web.json_body(request)
    let (file_info_id, upload_id) = svc.initiate_multipart(
      ctx,
      @core.get_i64(body, "size").unwrap_or(0L),
      @core.text_or(body, "originalFilename", ""),
      @core.text_or(body, "contentType", ""),
      normalize_object_type(@core.text_or(body, "objectType", "")),
    )
    // fileInfoId 一律字符串（全局约定 §5：雪花 id 出数字面量会在前端 JSON.parse 丢精度）
    let out : Json = {
      "fileInfoId": Json::string(file_info_id.to_string()),
      "uploadId": Json::string(upload_id),
    }
    @core.ok_data(out)
  })
  let upload_part_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let raw = request.body.binary() catch {
      _ => Bytes::from_array([])
    }
    let parts = multipart_parts(raw, header_of(request, "Content-Type"))
    match file_part_of(parts) {
      None => raise @core.MldongError::InvalidParam("multipart/form-data 文件域缺失")
      Some(fp) => {
        // partNumber/fileInfoId 是**表单文本域**（boot2 用 @RequestParam、fastapi 用 Form(...)）
        let part_number = field_int(parts, "partNumber")
        let file_info_id = field_int64(parts, "fileInfoId")
        svc.upload_part(ctx, file_info_id, part_number, fp.content)
      }
    }
    @core.ok_empty()
  })
  let complete_multipart_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let d = svc.complete_multipart(ctx, need_file_info_id(@web.json_body(request)))
    let out : Json = {
      // boot2 出口三键：fullUrl（带域名包装）/url/fileInfoId；moon 无域名配置，fullUrl 与 url 同值
      "fullUrl": Json::string(d.url),
      "url": Json::string(d.url),
      "fileInfoId": Json::string(d.id.to_string()),
    }
    @core.ok_data(out)
  })
  let abort_multipart_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    svc.abort_multipart(ctx, need_file_info_id(@web.json_body(request)))
    @core.ok_empty()
  })
  // ── 对象存储客户端直传三端点（契约 2026-12-20 直传立案 §3）──
  // 鉴权与 upload 同档＝仅登录、无权限码（main 已关推导；三条路径显式登记在
  // fileinfo_login_only_paths()）。本栈仅 local：initiate 统一业务失败
  // 「当前存储平台不支持直传」且不落行；complete/abort 的会话判定全量实现（换 S3 即生效）。
  // objectType 走与 upload/分片同一条边界闸 normalize_object_type（非法 99999999 拒绝）。
  let initiate_direct_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let body = @web.json_body(request)
    let initiated = svc.initiate_direct_upload(
      ctx,
      direct_filename_of(body),
      direct_content_type_of(body),
      direct_size_of(body),
      normalize_object_type(@core.text_or(body, "objectType", "")),
    )
    @core.ok_data(direct_credential_json(initiated))
  })
  let complete_direct_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let d = svc.complete_direct_upload(ctx, need_file_info_id(@web.json_body(request)))
    let out : Json = {
      // 出口三键与 upload/completeMultipartUpload 同形（fullUrl 与 url 同值，moon 无域名配置）
      "fullUrl": Json::string(d.url),
      "url": Json::string(d.url),
      "fileInfoId": Json::string(d.id.to_string()),
    }
    @core.ok_data(out)
  })
  let abort_direct_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    svc.abort_direct_upload(ctx, need_file_info_id(@web.json_body(request)))
    @core.ok_empty()
  })
  // 外部预览签发（POST /sys/fileInfo/previewLink，2026-12-05 案卷 §3.2）：鉴权档同
  // upload/download＝仅登录、无权限码（main 已关推导，未列进 policy rule 就是这个档）。
  // 三件配置任一为空＝功能关闭：回 externalPreviewUrl=null + expiresIn=0，**不是错误**——
  // 前端据此回落"该类型暂不支持在线预览"，内置四类预览与下载链路零变化。
  let preview_link_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ctx = @web.ctx_of(request)
    let id = need_file_info_id(@web.json_body(request))
    let row = try {
      svc.find_by_id(ctx, id)
    } catch {
      // 台账没这行按契约文案回 99999999（与 download 同档，B4 判据吃这句）；
      // 连不上库这类故障原样上抛，别拿业务话术盖住事故
      e => raise (
        if e.code() == 99990002 {
          @core.MldongError::InvalidParam("文件不存在")
        } else {
          e
        }
      )
    }
    // 文档件在通用签发口一律拒（防绕开文档模块 ACL，案卷 §3.4）；文案指回文档入口
    if row.object_type == Some("doc") {
      raise @core.MldongError::InvalidParam("文档文件请从文档入口访问")
    }
    let link = preview_external_url(
      config_of("PREVIEW_SERVICE_URL"),
      preview_base_of(config_of, request),
      config_of("PREVIEW_LINK_SECRET"),
      id.to_string(),
      opt_text(row.original_filename),
      opt_text(row.ext),
      @core.epoch_secs(),
    )
    let out : Json = {
      "externalPreviewUrl": match link {
        Some(u) => Json::string(u)
        None => Json::null()
      },
      "expiresIn": Json::number(if link is Some(_) { LINK_TTL.to_double() } else { 0.0 }),
    }
    @core.ok_data(out)
  })
  // 外部预览取流（GET /sys/fileInfo/preview/{token}/{filename}）：kkFileView 服务端回源不带会话，
  // 凭证就是签名 token ⇒ 免登录（fileinfo_policy 里 exempt 掉 preview/ 这一层前缀）。
  // 与其余端点不同，这里必须回**真实 HTTP 状态**：410 过期 / 403 签名非法或文档件 / 404 台账没这行。
  // 套上"HTTP 恒 200 + body code"信封，预览服务会把错误 JSON 当成文件内容存下来（＝坏缓存）。
  let preview_stream_handler : @mb.Handler = async fn(request, responder) {
    let ctx = @web.ctx_of(request)
    let token = path_param_of(request, "token").to_owned()
    let fid = try {
      verify_token(token, config_of("PREVIEW_LINK_SECRET"), @core.epoch_secs())
    } catch {
      Expired => {
        responder.send_json(
          preview_error_body(410, "预览链接已过期"),
          status=410,
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
        return
      }
      Invalid => {
        responder.send_json(
          preview_error_body(403, "预览链接无效"),
          status=403,
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
        return
      }
    }
    // id 段解不出整数＝token 不是我们签的（形状闸在 verify_token，这里是数值闸）
    let id = try {
      @string.parse_int64(fid)
    } catch {
      _ => {
        responder.send_json(
          preview_error_body(403, "预览链接无效"),
          status=403,
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
        return
      }
    }
    // 台账行只用来判文档件：查不到（或查不动）一律按 404 回，不把内部异常文案吐给外部服务
    let row = try {
      svc.find_by_id(ctx, id)
    } catch {
      _ => {
        responder.send_json(
          preview_error_body(404, "文件不存在"),
          status=404,
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
        return
      }
    }
    if row.object_type == Some("doc") {
      responder.send_json(
        preview_error_body(403, "文档文件请从文档入口访问"),
        status=403,
        headers=[("Content-Type", "application/json; charset=utf-8")],
      ) catch {
        _ => ()
      }
      return
    }
    let mut headers_out = false
    try {
      let (key, name, raw_ct) = svc.download_target(ctx, id, "")
      let ct = if raw_ct.is_empty() { "application/octet-stream" } else { raw_ct }
      // 先取首块再发头（同 download）：对象不在不能先把 200 + inline 头写出去
      let mut chunk = svc.read_object(ctx, key, 0L, DOWNLOAD_CHUNK)
      let writer = responder.respond(
        status=200,
        headers=[
          ("Content-Type", ct),
          ("Content-Disposition", content_disposition_kind(name, "inline")),
        ],
      ) catch {
        _ => raise @core.MldongError::Internal("预览响应写出失败")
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
          chunk = svc.read_object(ctx, key, offset, DOWNLOAD_CHUNK)
          offset = offset + n.to_int64()
        }
      }
    } catch {
      _ => if !headers_out {
        // 头未出＝回契约 404；头已出＝只能断流，再拼 JSON 会把信封写进文件体（同 download 口径）
        responder.send_json(
          preview_error_body(404, "文件不存在"),
          status=404,
          headers=[("Content-Type", "application/json; charset=utf-8")],
        ) catch {
          _ => ()
        }
      }
    }
  }
  g.post(ctx, "/sys/fileInfo/upload", upload_handler)
  g.post(ctx, "/sys/fileInfo/download", download_handler)
  g.post(ctx, "/sys/fileInfo/getFileInfoByIds", by_ids_handler)
  g.post(ctx, "/sys/fileInfo/page", page_handler)
  g.post(ctx, "/sys/fileInfo/initiateMultipartUpload", initiate_multipart_handler)
  g.post(ctx, "/sys/fileInfo/uploadPart", upload_part_handler)
  g.post(ctx, "/sys/fileInfo/completeMultipartUpload", complete_multipart_handler)
  g.post(ctx, "/sys/fileInfo/abortMultipartUpload", abort_multipart_handler)
  g.post(ctx, "/sys/fileInfo/initiateDirectUpload", initiate_direct_handler)
  g.post(ctx, "/sys/fileInfo/completeDirectUpload", complete_direct_handler)
  g.post(ctx, "/sys/fileInfo/abortDirectUpload", abort_direct_handler)
  g.post(ctx, "/sys/fileInfo/previewLink", preview_link_handler)
  g.get(ctx, "/sys/fileInfo/preview/:token/:filename", preview_stream_handler)
}

///|
/// complete/abort 的 fileInfoId：字符串/数字双形态都收（全局约定 §5 入参容错），缺/非法即参数错
fn need_file_info_id(body : Json) -> Int64 raise @core.MldongError {
  match @core.get_i64(body, "fileInfoId") {
    Some(v) if v > 0L => v
    _ => raise @core.MldongError::InvalidParam("fileInfoId 不能为空")
  }
}

///|
/// initiate 入参 originalFilename：trim 后非空（文案与 GoFrame 参考一致）
fn direct_filename_of(body : Json) -> String raise @core.MldongError {
  let name = @core.text_or(body, "originalFilename", "").trim().to_owned()
  if name.is_empty() {
    raise @core.MldongError::InvalidParam("请输入originalFilename")
  }
  name
}

///|
/// initiate 入参 contentType：缺省/空白回落 application/octet-stream（§3.1）
fn direct_content_type_of(body : Json) -> String {
  let ct = @core.text_or(body, "contentType", "").trim().to_owned()
  if ct.is_empty() { "application/octet-stream" } else { ct }
}

///|
/// initiate 入参 size：非负整数，兼容数字与数字字符串（§3.1，与既有分片入参一致）。
/// 缺失/空串「请输入size」；非整数/负数「size 非法，必须为非负整数」——统一 99999999 出口。
fn direct_size_of(body : Json) -> Int64 raise @core.MldongError {
  match body {
    { "size": Number(n, ..), .. } =>
      if n >= 0.0 && n.to_int64() >= 0L {
        n.to_int64()
      } else {
        raise @core.MldongError::InvalidParam("size 非法，必须为非负整数")
      }
    { "size": String(s), .. } => {
      let text = s.trim()
      if text.is_empty() {
        raise @core.MldongError::InvalidParam("请输入size")
      }
      let v : Int64 = @string.parse_int64(text) catch {
        _ => raise @core.MldongError::InvalidParam("size 非法，必须为非负整数")
      }
      if v < 0L {
        raise @core.MldongError::InvalidParam("size 非法，必须为非负整数")
      }
      v
    }
    { "size": _, .. } => raise @core.MldongError::InvalidParam("size 非法，必须为非负整数")
    _ => raise @core.MldongError::InvalidParam("请输入size")
  }
}

///|
/// 直传凭证响应（§3.1 固定八键；前端/CI 只认这套）：
/// fileInfoId 一律字符串防 JS 精度丢失；uploadHeaders/uploadFields 恒为对象，
/// 空表序列化成 `{}` 而不是 null——**不得出现 Authorization/AK/SK**。
fn direct_credential_json(initiated : @svc.DirectUploadInitiated) -> Json {
  let cred = initiated.credential
  {
    "fileInfoId": Json::string(initiated.file_info_id.to_string()),
    "objectKey": Json::string(initiated.object_key),
    "uploadMethod": Json::string(cred.upload_method),
    "uploadUrl": Json::string(cred.upload_url),
    "uploadHeaders": str_map_json(cred.upload_headers),
    "uploadFields": str_map_json(cred.upload_fields),
    "fileFieldName": Json::string(cred.file_field_name),
    "expiresIn": Json::number(cred.expires_in.to_double()),
  }
}

///|
/// Map[String, String] → Json 对象（空表也是 `{}`，不能是 null）
fn str_map_json(m : Map[String, String]) -> Json {
  let out : Map[String, Json] = Map([])
  for k, v in m {
    out[k] = Json::string(v)
  }
  Json(out)
}

///|
/// objectType 写侧越界闸（契约 06-文件杂项「objectType 校验面」，UC-0601/0604；2026-12-04 案卷 §9）。
/// 为什么必须拦：这个串由调用方直给（upload 的表单字段 / initiateMultipartUpload 的 body），
/// 在家族契约的 local 平台上它直接参与落盘目录——本栈现读的 `LocalStorage::plan_object`
/// 只用 `{root}/yyyyMM`，串本身暂时只落 `sys_file_info.object_type` 列，但存储端口是给云后端
/// 复用的（谁都可能按契约拿它拼目录），闸必须立在边界而不是跟着某一版的拼法走。
/// 读侧同族守卫是 `file_storage.mbt` 的 `local_object_path`（`..` 段一律当不存在），写侧此前是空的。
/// 口径：先 trim（与 python/java/nestjs 三支同形）——空/全空白 → 回落 `default`；
/// trim 后不匹配 `^[a-z0-9_-]{1,32}$` → 99999999 拒绝（`InvalidParam` 即此码）。
/// **只剥首尾空白、不清洗串内**：`a/../b`、`..`、绝对路径、大写、超长一律拒，
/// 清洗会让调用方传错永远看不出来。拒绝发生在 service 调用之前，天然无副作用
/// （不建目录、不落盘、不写台账行）。
fn normalize_object_type(raw : String) -> String raise @core.MldongError {
  let value = raw.trim().to_owned()
  if value.is_empty() {
    "default"
  } else if is_object_type_safe(value) {
    value
  } else {
    raise @core.MldongError::InvalidParam(
      "objectType 非法，只允许小写字母、数字、下划线和短横线，长度 1-32",
    )
  }
}

///|
/// `^[a-z0-9_-]{1,32}$` 的手写等价判定：本栈没引 regex 依赖，逐字符分类即可
/// （`core/query.mbt` 的列名白名单 `is_field_safe` 同手法）。长度按**字符**数（1..32），
/// 控制字符与大小写越界、`/` `\` `.` 空格全部落进"非白名单字符"这一支。
fn is_object_type_safe(v : String) -> Bool {
  let n = v.length()
  if n < 1 || n > 32 {
    return false
  }
  let mut ok = true
  for ch in v {
    if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {
      ok = false
      break
    }
  }
  ok
}

///|
fn header_of(request : @mb.Request, name : String) -> String {
  match request.headers.get(name) {
    Some(v) => v.to_owned()
    None => ""
  }
}

///|
/// 受控下载的分块大小（64KB，与 @fs 读侧惯例同档）
const DOWNLOAD_CHUNK : Int = 65536

///|
/// RFC 5987/6266 下载头：ASCII 兜底 filename ＋ UTF-8 真名 filename*，
/// 中文名不再靠前端 blob 兜底（与 goframe/gin/fastapi/flask/django/nestjs 同形）。
fn content_disposition(filename : String) -> String {
  content_disposition_kind(filename, "attachment")
}

///|
/// 带 disposition 档位的那一条：预览回源要 `inline`（浏览器/预览服务就地渲染而不是存盘），
/// 其余一律按 `attachment` 收——不给调用方把头拼坏的机会（fastapi build_content_disposition 同形）
fn content_disposition_kind(filename : String, disposition : String) -> String {
  let kind = if disposition == "inline" { "inline" } else { "attachment" }
  let name = if filename.is_empty() { "file" } else { filename }
  let ascii : Array[Char] = []
  for ch in name {
    if ch >= ' ' && ch <= '~' && ch != '"' && ch != '\\' {
      ascii.push(ch)
    }
  }
  let fallback_text = String::from_array(ascii).trim().to_owned()
  let fallback = if fallback_text.is_empty() { "file" } else { fallback_text }
  kind + "; filename=\"" + fallback + "\"; filename*=UTF-8''" + percent_encode(name)
}

///|
/// RFC 5987 ext-value 的百分号编码：unreserved = A-Za-z0-9-._~，其余逐字节 %XX。
/// 按**字节**遍历（中文名是多字节，按 Char 编会漏掉高位字节）；本栈没有现成的 uri 件出口，
/// 这里只需字节级映射，不为一个头引入依赖。
fn percent_encode(text : String) -> String {
  let mut out = ""
  for b in @utf8.encode(text) {
    let v = b.to_int()
    let digit = v >= 48 && v <= 57
    let upper = v >= 65 && v <= 90
    let lower = v >= 97 && v <= 122
    let mark = v == 45 || v == 46 || v == 95 || v == 126
    if digit || upper || lower || mark {
      out = out + v.unsafe_to_char().to_string()
    } else {
      out = out + "%" + hex_digit(v / 16) + hex_digit(v % 16)
    }
  }
  out
}

///|
/// 半字节 → 大写十六进制字符（0-9A-F）
fn hex_digit(n : Int) -> String {
  if n < 10 {
    ('0'.to_int() + n).unsafe_to_char().to_string()
  } else {
    ('A'.to_int() + n - 10).unsafe_to_char().to_string()
  }
}

///|
fn query_of(request : @mb.Request, name : String) -> String {
  match request.query().get(name) {
    Some(v) => v
    None => ""
  }
}

///|
/// multipart/form-data 的一段：文本域只有 name，文件域另有 filename/content_type
priv struct MPart {
  name : String
  filename : String
  content_type : String
  content : Bytes
}

///|
/// 单个扫描器吃下**全部**分段（形状假设同旧版：boundary 行 --{b}\r\n、头块 \r\n\r\n 结束、
/// 尾标 --{b}--）。uploadPart 要同时拿文件域与 partNumber/fileInfoId 文本域，
/// upload 要文件域与 objectType 文本域——两边都走这里，不养第二份 walker。
fn multipart_parts(raw : Bytes, content_type : String) -> Array[MPart] {
  let out : Array[MPart] = []
  let bidx = find_substring(content_type, "boundary=")
  if bidx < 0 {
    return out
  }
  let mut boundary = content_type[bidx + 9:].to_owned()
  if boundary.has_prefix("\"") {
    boundary = boundary[1:].to_owned()
    let q = find_substring(boundary, "\"")
    if q >= 0 {
      boundary = boundary[1:q].to_owned()
    }
  } else {
    let semi = find_substring(boundary, ";")
    if semi >= 0 {
      boundary = boundary[:semi].to_owned()
    }
  }
  if boundary.is_empty() {
    return out
  }
  let bmark : Bytes = bytes_of("--" + boundary)
  let n = raw.length()
  let mut i = 0
  while i < n {
    let start_at = find_bytes(raw[:], bmark[:], i)
    if start_at < 0 {
      return out
    }
    let mut p = start_at + bmark.length()
    if p + 1 < n && raw[p] == b'-' && raw[p + 1] == b'-' {
      return out
    }
    if p + 1 < n && raw[p] == b'\r' && raw[p + 1] == b'\n' {
      p = p + 2
    }
    let head_end = find_bytes(raw, bytes_of("\r\n\r\n"), p)
    if head_end < 0 {
      return out
    }
    let next = find_bytes(raw[:], bmark[:], head_end + 4)
    if next < 0 {
      return out
    }
    let mut body_end = next
    if body_end - 2 >= head_end + 4 && raw[body_end - 2] == b'\r' && raw[body_end - 1] == b'\n' {
      body_end = body_end - 2
    }
    let head = bytes_text(raw[p:head_end])
    out.push(MPart::{
      name: match header_param(head, "name") { Some(v) => v ; None => "" },
      filename: match header_param(head, "filename") { Some(v) => v ; None => "" },
      content_type: match header_param(head, "Content-Type") {
        Some(v) => v
        None => match header_param(head, "content-type") { Some(v) => v ; None => "" }
      },
      content: raw[head_end + 4:body_end].to_owned(),
    })
    i = next
  }
  out
}

///|
/// 第一个带 filename 的分段（普通上传/分片上传取文件内容都靠它）
fn file_part_of(parts : Array[MPart]) -> MPart? {
  let mut hit : MPart? = None
  for p in parts {
    if !p.filename.is_empty() && hit is None {
      hit = Some(p)
    }
  }
  hit
}

///|
fn field_text(parts : Array[MPart], name : String) -> String {
  let mut out = ""
  for p in parts {
    if p.name == name && p.filename.is_empty() && out.is_empty() {
      out = bytes_text(p.content[:])
    }
  }
  out
}

///|
fn field_int(parts : Array[MPart], name : String) -> Int raise @core.MldongError {
  let text = field_text(parts, name)
  if text.is_empty() {
    raise @core.MldongError::InvalidParam("表单字段缺失: " + name)
  }
  try {
    @string.parse_int(text)
  } catch {
    _ => raise @core.MldongError::InvalidParam("表单字段非整数: " + name)
  }
}

///|
fn field_int64(parts : Array[MPart], name : String) -> Int64 raise @core.MldongError {
  let text = field_text(parts, name)
  if text.is_empty() {
    raise @core.MldongError::InvalidParam("表单字段缺失: " + name)
  }
  try {
    @string.parse_int64(text)
  } catch {
    _ => raise @core.MldongError::InvalidParam("表单字段非整数: " + name)
  }
}

///|
fn bytes_of(s : String) -> Bytes {
  // 调用方只喂 ASCII（boundary/CRLF/双 CRLF）——逐字符取低字节装配
  let buf : Array[Byte] = []
  for ch in s {
    buf.push((ch.to_int() & 0xFF).to_byte())
  }
  Bytes::from_iter(buf.iter())
}

///|
fn bytes_text(v : BytesView) -> String {
  @utf8.decode_lossy(v)
}

///|
/// 字节序列查找（朴素算法；上传体量小够用）
fn find_bytes(raw : BytesView, pat : BytesView, from : Int) -> Int {
  let n = raw.length()
  let m = pat.length()
  if m == 0 || n < m {
    return -1
  }
  let mut i = from
  while i <= n - m {
    let mut ok = true
    let mut j = 0
    while j < m {
      if raw[i + j] != pat[j] {
        ok = false
        break
      }
      j = j + 1
    }
    if ok {
      return i
    }
    i = i + 1
  }
  -1
}

///|
fn find_substring(s : String, sub : String) -> Int {
  let n = s.length()
  let m = sub.length()
  if m == 0 || n < m {
    return -1
  }
  let mut i = 0
  while i <= n - m {
    if s[i:i + m].to_owned() == sub {
      return i
    }
    i = i + 1
  }
  -1
}

///|
/// 头块里取 form 参数（name="x" / filename="x" / Content-Type: y 三种形状）
fn header_param(head : String, key : String) -> String? {
  // 形状1：key="value"（name/filename）
  let k = key + "=\""
  let i = find_substring(head, k)
  if i >= 0 {
    let rest = head[i + k.length():].to_owned()
    let j = find_substring(rest, "\"")
    if j >= 0 {
      return Some(rest[:j].to_owned())
    }
  }
  // 形状2：key: value（Content-Type）
  let k2 = key + ": "
  let i2 = find_substring(head, k2)
  if i2 >= 0 {
    let rest = head[i2 + k2.length():].to_owned()
    let j = find_substring(rest, "\r")
    if j >= 0 {
      return Some(rest[:j].to_owned())
    }
    return Some(rest)
  }
  None
}

///|
/// 取流端的错误体：仍是统一三键 code/msg/data，差别只在 HTTP 状态码是真的（案卷 §3.2）
fn preview_error_body(status : Int32, msg : String) -> Json {
  {
    "code": Json::number(status.to_double()),
    "msg": Json::string(msg),
    "data": Json::null(),
  }
}

///|
/// 没配 PUBLIC_BASE_URL 时按当前请求头兜底拼 origin。
/// 反代/容器场景必须由 PUBLIC_BASE_URL 显式给对外值——预览服务回访不到内网地址时，
/// 这条链就是"签发成功但预览白页"，兜底只当开发便利。
fn request_origin(request : @mb.Request) -> String {
  let host0 = header_of(request, "X-Forwarded-Host")
  let host = if host0.is_empty() { header_of(request, "Host") } else { host0 }
  if host.is_empty() {
    ""
  } else {
    let proto0 = header_of(request, "X-Forwarded-Proto")
    let proto = if proto0.is_empty() { "http" } else { proto0 }
    proto + "://" + host
  }
}

///|
/// 直链域名：PUBLIC_BASE_URL 优先，空则退回请求里的 origin
fn preview_base_of(config_of : (String) -> String, request : @mb.Request) -> String {
  let cfg = config_of("PUBLIC_BASE_URL")
  if cfg.is_empty() { request_origin(request) } else { cfg }
}

///|
/// 可选文本列取串（无值当空串，拼路径/补后缀都吃空串）
fn opt_text(v : String?) -> String {
  match v {
    Some(s) => s
    None => ""
  }
}
