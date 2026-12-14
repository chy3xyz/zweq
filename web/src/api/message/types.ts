export interface LogItem {
  id: number;
  account_id: number;
  msg_id: string;
  openid: string;
  msg_type: string;
  event: string;
  content: string;
  reply_type: string;
  reply_content: string;
  created_at: number;
}

export interface LogListResult {
  list: LogItem[];
  total: number;
  page: number;
  pageSize: number;
}

/** 模板消息的 data 项（key 对应模板里的占位符）。 */
export interface TemplateDataItem {
  key: string;
  value: string;
  color?: string;
}

/** 模板消息 / 群发的成功响应。 */
export interface SendResult {
  msgid: number;
}

/**
 * datacube 的响应是透传的微信原始 JSON（不是 envelope），结构随 api 而变：
 * 常见形状是 { list: [{ ref_date, ... }] }。前端只做表格化展示。
 */
export type DatacubeResult = Record<string, unknown>;
