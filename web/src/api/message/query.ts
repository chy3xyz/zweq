import { getEnvelope, http, postEnvelope } from '#ui/api/client';

import { LOG_PATH, logListQuery } from './path';
import type { DatacubeResult, LogItem, LogListResult, SendResult, TemplateDataItem } from './types';

export async function listLogs(page: number, pageSize: number, accountId: number): Promise<LogListResult> {
  return getEnvelope<LogListResult>(logListQuery(page, pageSize, accountId));
}

export async function sendCustomerText(accountId: number, openid: string, content: string): Promise<void> {
  await postEnvelope<null>(LOG_PATH.customerText, {
    account_id: accountId,
    openid,
    content,
  });
}

export async function sendTemplate(
  accountId: number,
  openid: string,
  templateId: string,
  data: TemplateDataItem[],
): Promise<SendResult> {
  return postEnvelope<SendResult>(LOG_PATH.template, {
    account_id: accountId,
    openid,
    template_id: templateId,
    data,
  });
}

export async function sendBroadcast(accountId: number, tagId: number, content: string): Promise<SendResult> {
  return postEnvelope<SendResult>(LOG_PATH.broadcast, {
    account_id: accountId,
    tag_id: tagId,
    content,
  });
}

/**
 * datacube 走裸 http：后端用 ctx.text(200, data) 透传微信原始 JSON，不套 envelope，
 * 所以不能用 postEnvelope（它按 {code,msg,data} 解包）。
 */
export async function getDatacube(
  accountId: number,
  api: string,
  beginDate: string,
  endDate: string,
): Promise<DatacubeResult> {
  const { data } = await http.post(LOG_PATH.datacube, {
    account_id: accountId,
    api,
    begin_date: beginDate,
    end_date: endDate,
  });
  if (typeof data === 'string') {
    return JSON.parse(data) as DatacubeResult;
  }
  return data as DatacubeResult;
}

export type { DatacubeResult, LogItem, LogListResult, SendResult, TemplateDataItem };
