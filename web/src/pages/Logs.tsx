import { For, Show, createMemo, createSignal } from 'solid-js';

import {
  getDatacube,
  listLogs,
  sendBroadcast,
  sendCustomerText,
  sendTemplate,
  type DatacubeResult,
  type LogItem,
  type TemplateDataItem,
} from '#ui/api';
import AccountRequiredBanner from '#ui/components/AccountRequiredBanner';
import AdminCrudPage from '#ui/components/AdminCrudPage';
import BaseModal from '#ui/components/BaseModal';
import DataTable, { type Column } from '#ui/components/DataTable';
import FormField from '#ui/components/FormField';
import SearchBar, { type SearchField, type SearchValues } from '#ui/components/SearchBar';
import Tabs from '#ui/components/Tabs';
import { useAccountId, useFeedback, usePaged } from '#ui/hooks';
import { formatDateTime } from '#ui/utils';

const PAGE_SIZE = 20;
const TABS = ['消息日志', '手动客服消息', '模板消息', '群发', '数据统计'] as const;

const DATACUBE_APIS = [
  { value: 'getusersummary', label: '用户增减数据' },
  { value: 'getusercumulate', label: '累计用户数据' },
  { value: 'getarticlesummary', label: '图文群发每日数据' },
  { value: 'getinterfacesummary', label: '接口分析数据' },
] as const;

const SEARCH_FIELDS: SearchField[] = [
  { kind: 'text', key: 'keyword', label: 'OpenID / 内容', placeholder: '输入关键字后查询' },
];

function Logs() {
  const { accountId } = useAccountId();
  const feedback = useFeedback();
  const [filters, setFilters] = createSignal<SearchValues>({});
  const [activeTab, setActiveTab] = createSignal<(typeof TABS)[number]>('消息日志');

  const paged = usePaged<LogItem>(
    (page, pageSize) => listLogs(page, pageSize, accountId()),
    PAGE_SIZE,
    accountId,
  );

  const filteredItems = createMemo(() => {
    const keyword = filters().keyword?.trim().toLowerCase();
    if (!keyword) return paged.items();
    return paged.items().filter(
      (l) =>
        l.openid.toLowerCase().includes(keyword) ||
        l.content.toLowerCase().includes(keyword) ||
        (l.reply_content && l.reply_content.toLowerCase().includes(keyword)),
    );
  });

  // Detail modal
  const [detailLog, setDetailLog] = createSignal<LogItem | null>(null);

  // Manual customer message
  const [manualOpenid, setManualOpenid] = createSignal('');
  const [manualContent, setManualContent] = createSignal('');
  const [manualSubmitting, setManualSubmitting] = createSignal(false);

  const openDetail = (log: LogItem) => setDetailLog(log);
  const closeDetail = () => setDetailLog(null);

  const onSendManual = async (e: SubmitEvent) => {
    e.preventDefault();
    if (manualSubmitting() || accountId() <= 0) return;

    const openid = manualOpenid().trim();
    const content = manualContent().trim();
    if (!openid || !content) {
      feedback.toast('OpenID 和消息内容不能为空', 'error');
      return;
    }

    setManualSubmitting(true);
    try {
      await sendCustomerText(accountId(), openid, content);
      feedback.toast('客服消息已发送');
      setManualContent('');
    } catch (err) {
      feedback.toast(err instanceof Error ? err.message : '发送失败', 'error');
    } finally {
      setManualSubmitting(false);
    }
  };

  // 模板消息
  const [tplOpenid, setTplOpenid] = createSignal('');
  const [tplId, setTplId] = createSignal('');
  const [tplData, setTplData] = createSignal('');
  const [tplSubmitting, setTplSubmitting] = createSignal(false);

  const onSendTemplate = async (e: SubmitEvent) => {
    e.preventDefault();
    if (tplSubmitting() || accountId() <= 0) return;

    const openid = tplOpenid().trim();
    const templateId = tplId().trim();
    if (!openid || !templateId) {
      feedback.toast('OpenID 和模板 ID 不能为空', 'error');
      return;
    }

    // 每行一条 key=value；空行忽略，缺 = 的行直接报错（避免发出半截模板）。
    const items: TemplateDataItem[] = [];
    for (const raw of tplData().split('\n')) {
      const line = raw.trim();
      if (!line) continue;
      const eq = line.indexOf('=');
      if (eq <= 0) {
        feedback.toast('模板变量格式应为 key=value：' + line, 'error');
        return;
      }
      items.push({ key: line.slice(0, eq).trim(), value: line.slice(eq + 1).trim() });
    }
    if (items.length === 0) {
      feedback.toast('至少填一条模板变量', 'error');
      return;
    }

    setTplSubmitting(true);
    try {
      const res = await sendTemplate(accountId(), openid, templateId, items);
      feedback.toast('模板消息已发送（msgid=' + res.msgid + '）');
      setTplData('');
    } catch (err) {
      feedback.toast(err instanceof Error ? err.message : '发送失败', 'error');
    } finally {
      setTplSubmitting(false);
    }
  };

  // 群发（tag_id <= 0 = 全部粉丝）
  const [bcTagId, setBcTagId] = createSignal('0');
  const [bcContent, setBcContent] = createSignal('');
  const [bcSubmitting, setBcSubmitting] = createSignal(false);

  const onSendBroadcast = async (e: SubmitEvent) => {
    e.preventDefault();
    if (bcSubmitting() || accountId() <= 0) return;

    const content = bcContent().trim();
    const tagId = Number.parseInt(bcTagId(), 10);
    if (!content) {
      feedback.toast('群发内容不能为空', 'error');
      return;
    }
    if (!Number.isFinite(tagId) || tagId < 0) {
      feedback.toast('标签 ID 需为非负整数（0 = 全部粉丝）', 'error');
      return;
    }
    // 群发不可撤回，发之前必须二次确认。
    if (!window.confirm(tagId > 0 ? '确认向标签 ' + tagId + ' 的粉丝群发？' : '确认向全部粉丝群发？')) return;

    setBcSubmitting(true);
    try {
      const res = await sendBroadcast(accountId(), tagId, content);
      feedback.toast('群发已提交（msg_id=' + res.msgid + '）');
      setBcContent('');
    } catch (err) {
      feedback.toast(err instanceof Error ? err.message : '发送失败', 'error');
    } finally {
      setBcSubmitting(false);
    }
  };

  // 数据统计（datacube，响应是微信原始 JSON）
  const [dcApi, setDcApi] = createSignal<string>('getusersummary');
  const [dcBegin, setDcBegin] = createSignal('');
  const [dcEnd, setDcEnd] = createSignal('');
  const [dcLoading, setDcLoading] = createSignal(false);
  const [dcResult, setDcResult] = createSignal<DatacubeResult | null>(null);

  const dcRows = createMemo<Record<string, unknown>[]>(() => {
    const result = dcResult();
    const list = result?.list;
    return Array.isArray(list) ? (list as Record<string, unknown>[]) : [];
  });

  const dcColumns = createMemo<string[]>(() => {
    const rows = dcRows();
    return rows.length > 0 ? Object.keys(rows[0]) : [];
  });

  const onQueryDatacube = async (e: SubmitEvent) => {
    e.preventDefault();
    if (dcLoading() || accountId() <= 0) return;
    if (!dcBegin() || !dcEnd()) {
      feedback.toast('请选择开始与结束日期', 'error');
      return;
    }

    setDcLoading(true);
    try {
      setDcResult(await getDatacube(accountId(), dcApi(), dcBegin(), dcEnd()));
    } catch (err) {
      setDcResult(null);
      feedback.toast(err instanceof Error ? err.message : '查询失败', 'error');
    } finally {
      setDcLoading(false);
    }
  };

  const columns: Column<LogItem>[] = [
    { key: 'id', title: 'ID', render: (l) => <span class="font-mono text-xs">{l.id}</span> },
    {
      key: 'msg_type',
      title: '类型',
      render: (l) => (
        <span class="badge badge-sm badge-ghost">
          {l.msg_type}
          {l.event && ` / ${l.event}`}
        </span>
      ),
    },
    { key: 'openid', title: '粉丝', render: (l) => <span class="font-mono text-xs">{l.openid.slice(0, 20)}…</span> },
    { key: 'content', title: '消息内容', render: (l) => <span class="max-w-[240px] truncate text-sm">{l.content}</span> },
    {
      key: 'reply_content',
      title: '回复',
      render: (l) => (
        <span class={`max-w-[240px] truncate text-sm ${l.reply_content ? '' : 'text-base-content/40'}`}>
          {l.reply_content || '-'}
        </span>
      ),
    },
    { key: 'created_at', title: '时间', render: (l) => <span class="text-sm text-base-content/70">{formatDateTime(l.created_at)}</span> },
  ];

  return (
    <AdminCrudPage
      title="消息日志"
      description="微信公众号服务器回调日志"
      total={paged.total()}
      onRefresh={() => void paged.refresh()}
      search={<SearchBar fields={SEARCH_FIELDS} loading={paged.loading()} onSearch={setFilters} />}
    >
      <AccountRequiredBanner />

      <Tabs tabs={[...TABS]} active={activeTab()} onChange={setActiveTab} class="mb-4" />

      <Show when={activeTab() === '消息日志'}>
        <DataTable
          columns={columns}
          rows={filteredItems()}
          rowKey={(l) => l.id}
          total={paged.total()}
          page={paged.page()}
          totalPages={paged.totalPages()}
          loading={paged.loading()}
          error={paged.error()}
          emptyText="暂无日志"
          onPageChange={(p) => void paged.reload(p)}
          actions={(l) => (
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => openDetail(l)}>
              详情
            </button>
          )}
        />
      </Show>

      <Show when={activeTab() === '手动客服消息'}>
        <form onSubmit={onSendManual} class="space-y-4">
          <FormField label="OpenID" required>
            <input
              type="text"
              class="input input-bordered input-sm w-full font-mono"
              placeholder="粉丝 OpenID"
              value={manualOpenid()}
              onInput={(e) => setManualOpenid(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <FormField label="消息内容" required>
            <textarea
              class="textarea textarea-bordered w-full"
              rows={5}
              placeholder="输入要发送的客服文本消息"
              value={manualContent()}
              onInput={(e) => setManualContent(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <div class="flex justify-end">
            <button
              type="submit"
              class="btn btn-primary btn-sm"
              disabled={manualSubmitting() || accountId() <= 0}
            >
              <Show when={manualSubmitting()}>
                <span class="loading loading-spinner loading-xs" />
              </Show>
              {manualSubmitting() ? '发送中…' : '发送'}
            </button>
          </div>
        </form>
      </Show>

      <Show when={activeTab() === '模板消息'}>
        <form onSubmit={onSendTemplate} class="space-y-4">
          <FormField label="OpenID" required>
            <input
              type="text"
              class="input input-bordered input-sm w-full font-mono"
              placeholder="粉丝 OpenID"
              value={tplOpenid()}
              onInput={(e) => setTplOpenid(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <FormField label="模板 ID" required>
            <input
              type="text"
              class="input input-bordered input-sm w-full font-mono"
              placeholder="微信模板消息 ID"
              value={tplId()}
              onInput={(e) => setTplId(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <FormField label="模板变量（每行一条 key=value）" required>
            <textarea
              class="textarea textarea-bordered w-full font-mono"
              rows={5}
              placeholder={'first=您好\nkeyword1=订单 42'}
              value={tplData()}
              onInput={(e) => setTplData(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <div class="flex justify-end">
            <button type="submit" class="btn btn-primary btn-sm" disabled={tplSubmitting() || accountId() <= 0}>
              <Show when={tplSubmitting()}>
                <span class="loading loading-spinner loading-xs" />
              </Show>
              {tplSubmitting() ? '发送中…' : '发送'}
            </button>
          </div>
        </form>
      </Show>

      <Show when={activeTab() === '群发'}>
        <form onSubmit={onSendBroadcast} class="space-y-4">
          <FormField label="粉丝标签 ID（0 = 全部粉丝）" required>
            <input
              type="number"
              min="0"
              class="input input-bordered input-sm w-full font-mono"
              value={bcTagId()}
              onInput={(e) => setBcTagId(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <FormField label="群发内容" required>
            <textarea
              class="textarea textarea-bordered w-full"
              rows={5}
              placeholder="输入要群发的文本内容（提交前会二次确认）"
              value={bcContent()}
              onInput={(e) => setBcContent(e.currentTarget.value)}
              disabled={accountId() <= 0}
              required
            />
          </FormField>

          <div class="flex justify-end">
            <button type="submit" class="btn btn-primary btn-sm" disabled={bcSubmitting() || accountId() <= 0}>
              <Show when={bcSubmitting()}>
                <span class="loading loading-spinner loading-xs" />
              </Show>
              {bcSubmitting() ? '提交中…' : '群发'}
            </button>
          </div>
        </form>
      </Show>

      <Show when={activeTab() === '数据统计'}>
        <form onSubmit={onQueryDatacube} class="space-y-4">
          <div class="grid grid-cols-1 gap-4 md:grid-cols-3">
            <FormField label="统计接口" required>
              <select
                class="select select-bordered select-sm w-full"
                value={dcApi()}
                onChange={(e) => setDcApi(e.currentTarget.value)}
                disabled={accountId() <= 0}
              >
                <For each={[...DATACUBE_APIS]}>{(a) => <option value={a.value}>{a.label}</option>}</For>
              </select>
            </FormField>

            <FormField label="开始日期" required>
              <input
                type="date"
                class="input input-bordered input-sm w-full"
                value={dcBegin()}
                onInput={(e) => setDcBegin(e.currentTarget.value)}
                disabled={accountId() <= 0}
                required
              />
            </FormField>

            <FormField label="结束日期" required>
              <input
                type="date"
                class="input input-bordered input-sm w-full"
                value={dcEnd()}
                onInput={(e) => setDcEnd(e.currentTarget.value)}
                disabled={accountId() <= 0}
                required
              />
            </FormField>
          </div>

          <div class="flex justify-end">
            <button type="submit" class="btn btn-primary btn-sm" disabled={dcLoading() || accountId() <= 0}>
              <Show when={dcLoading()}>
                <span class="loading loading-spinner loading-xs" />
              </Show>
              {dcLoading() ? '查询中…' : '查询'}
            </button>
          </div>
        </form>

        <Show when={dcRows().length > 0}>
          <div class="mt-4 overflow-x-auto rounded-lg border border-base-200">
            <table class="table table-zebra table-sm">
              <thead>
                <tr>
                  <For each={dcColumns()}>{(c) => <th>{c}</th>}</For>
                </tr>
              </thead>
              <tbody>
                <For each={dcRows()}>
                  {(row) => (
                    <tr>
                      <For each={dcColumns()}>{(c) => <td class="text-sm">{String(row[c] ?? '')}</td>}</For>
                    </tr>
                  )}
                </For>
              </tbody>
            </table>
          </div>
        </Show>

        <Show when={dcResult() !== null && dcRows().length === 0}>
          <pre class="mt-4 max-h-80 overflow-auto rounded-lg border border-base-200 bg-base-100 p-3 text-xs">
            {JSON.stringify(dcResult(), null, 2)}
          </pre>
        </Show>
      </Show>

      <BaseModal
        open={detailLog() !== null}
        title="消息详情"
        onClose={closeDetail}
        size="lg"
      >
        <Show when={detailLog()}>
          {(log) => (
            <div class="space-y-4 text-sm">
              <div class="grid grid-cols-2 gap-4">
                <FormField label="ID">
                  <span class="font-mono">{log().id}</span>
                </FormField>
                <FormField label="MsgID">
                  <span class="font-mono">{log().msg_id || '-'}</span>
                </FormField>
              </div>

              <FormField label="粉丝 OpenID">
                <span class="break-all font-mono">{log().openid}</span>
              </FormField>

              <div class="grid grid-cols-2 gap-4">
                <FormField label="消息类型">
                  <span class="badge badge-sm badge-ghost">{log().msg_type}</span>
                </FormField>
                <FormField label="事件">
                  <span class="badge badge-sm badge-ghost">{log().event || '-'}</span>
                </FormField>
              </div>

              <FormField label="消息内容">
                <div class="max-h-60 overflow-auto whitespace-pre-wrap rounded-lg border border-base-200 bg-base-100 p-3">
                  {log().content || '-'}
                </div>
              </FormField>

              <FormField label={`回复内容 (${log().reply_type || '-'})`}>
                <div class="max-h-60 overflow-auto whitespace-pre-wrap rounded-lg border border-base-200 bg-base-100 p-3">
                  {log().reply_content || '-'}
                </div>
              </FormField>

              <FormField label="创建时间">
                <span class="text-base-content/70">{formatDateTime(log().created_at)}</span>
              </FormField>
            </div>
          )}
        </Show>
      </BaseModal>
    </AdminCrudPage>
  );
}

export default Logs;
