// sys_file_info 入参契约 —— schema + parse + Req（moon_zod 唯一入口）；出参装配同层
// 〔cmd/gen 生成，可手改；重生成会覆盖本文件〕
// ⚠ FileInfoSaveReq / fileinfo_save_schema / fileinfo_req_of / fileinfo_parse_save /
//   fileinfo_parse_update 已随 /sys/fileInfo/save、/update 两个入口一起摘除（2026-12-05）：
//   它们只服务那两条直写通道。上传链路不吃这个 Req（upload_file / initiate_multipart /
//   complete_multipart 各自在 service 里就地装配 @entity.FileInfo），故整组可删。

///|
/// 分页入参：m_* 动态条件由 core 通用查询件解析，keywords 交 service 按列白名单应用
pub(all) struct FileInfoPageReq {
  page_num : Int
  page_size : Int
  m : @core.Wrapper
  keywords : String
  search_keys : String
}

///|
pub fn fileinfo_parse_page(body : Json) -> FileInfoPageReq raise @core.MldongError {
  let page_num = @core.get_int(body, "pageNum").unwrap_or(1)
  let page_size = @core.get_int(body, "pageSize").unwrap_or(10)
  if page_num <= 0 || page_size <= 0 {
    raise @core.MldongError::InvalidInput("分页参数非法")
  }
  {
    page_num,
    page_size,
    m: @core.parse_m_params(body, exclude=["pageNum", "pageSize", "keywords", "searchKeys", "orderBy"]),
    keywords: @core.text_or(body, "keywords", ""),
    search_keys: @core.text_or(body, "searchKeys", ""),
  }
}

///|
/// 出参装配：<Cls> → Json（camelCase；雪花 id 一律字符串化防 JS 精度丢失）
pub fn fileinfo_json(d : @entity.FileInfo) -> Json {
  {
    "id": d.id.to_string(),
    "url": Json::string(d.url),
    "size": jsnow(d.size),
    "sizeInfo": jstr(d.size_info),
    "filename": jstr(d.filename),
    "originalFilename": jstr(d.original_filename),
    "basePath": jstr(d.base_path),
    "path": jstr(d.path),
    "ext": jstr(d.ext),
    "contentType": jstr(d.content_type),
    "platform": jstr(d.platform),
    "thUrl": jstr(d.th_url),
    "thFilename": jstr(d.th_filename),
    "thSize": jsnow(d.th_size),
    "thSizeInfo": jstr(d.th_size_info),
    "thContentType": jstr(d.th_content_type),
    "objectId": jstr(d.object_id),
    "objectType": jstr(d.object_type),
    "attr": jstr(d.attr),
    "createTime": jstr(d.create_time),
    "createUser": jsnow(d.create_user),
    "updateTime": jstr(d.update_time),
    "updateUser": jsnow(d.update_user),
  }
}
