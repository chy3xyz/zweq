import { For, Show, createSignal } from 'solid-js';

import {
  cancelApp,
  deleteApp,
  getApp,
  getAppConfig,
  getAppHealth,
  getAppLogs,
  getAppPreflight,
  getAppRuntime,
  listAppModules,
  setAppModuleEnabled,
  installAppPackage,
  upgradeAppPackage,
  listApps,
  registerApp,
  setAppConfig,
  setAppStatus,
  startApp,
  stopApp,
  subscribeApp,
  trialApp,
  upsertAppPlan,
  type AppConfigResponse,
  type AppDetail,
  type AppHealth,
  type AppModuleItem,
  type AppItem,
  type AppPlanItem,
  type AppPreflight,
  type AppRuntime,
} from '#ui/api';
import AdminCrudPage from '#ui/components/AdminCrudPage';
import BaseModal from '#ui/components/BaseModal';
import DataTable, { type Column } from '#ui/components/DataTable';
import FormModal from '#ui/components/FormModal';
import Tabs from '#ui/components/Tabs';
import { useFeedback, usePaged } from '#ui/hooks';
import { formatDateTime } from '#ui/utils';

const DETAIL_TABS = ['订阅', '套餐', '配置', '模块', '运行', '日志'] as const;
type DetailTab = (typeof DETAIL_TABS)[number];

function yuan(cents: number) {
  return `¥${(cents / 100).toFixed(2)}`;
}

function expiresText(ts: number) {
  return ts === 0 ? '永久' : formatDateTime(ts);
}

function errorText(err: unknown) {
  return err instanceof Error ? err.message : '操作失败，请稍后重试';
}

function Apps() {
  const feedback = useFeedback();
  const paged = usePaged<AppItem>((page, pageSize) => listApps(page, pageSize), 20);

  const [installBusy, setInstallBusy] = createSignal(false);
  const onInstallPackage = async (e: Event & { currentTarget: HTMLInputElement }) => {
    const f = e.currentTarget.files?.[0];
    if (!f)
      return;
    setInstallBusy(true);
    try {
      const res = await installAppPackage(f);
      feedback.toast(`已安装 ${res.slug}（${res.files} 文件 / ${res.migrations} 迁移）`);
      e.currentTarget.value = '';
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setInstallBusy(false);
    }
  };

  // ── 注册 App ─────────────────────────────────────────
  const [createOpen, setCreateOpen] = createSignal(false);
  const [submitting, setSubmitting] = createSignal(false);
  const [formError, setFormError] = createSignal<string | null>(null);
  const [slug, setSlug] = createSignal('');
  const [name, setName] = createSignal('');
  const [version, setVersion] = createSignal('1.0.0');
  const [description, setDescription] = createSignal('');
  const [baseUrl, setBaseUrl] = createSignal('');
  const [secret, setSecret] = createSignal('');
  const [trialDays, setTrialDays] = createSignal(0);
  const [manifest, setManifest] = createSignal('{}');

  const openCreate = () => {
    setSlug('');
    setName('');
    setVersion('1.0.0');
    setDescription('');
    setBaseUrl('');
    setSecret('');
    setTrialDays(0);
    setManifest('{}');
    setFormError(null);
    setCreateOpen(true);
  };

  const onSubmitCreate = async (e: SubmitEvent) => {
    e.preventDefault();
    if (submitting())
      return;
    setSubmitting(true);
    setFormError(null);
    try {
      await registerApp({
        slug: slug().trim(),
        name: name().trim(),
        version: version().trim() || '1.0.0',
        description: description().trim(),
        base_url: baseUrl().trim(),
        secret: secret().trim(),
        trial_days: Number(trialDays()) || 0,
        manifest: manifest().trim() || '{}',
      });
      setCreateOpen(false);
      feedback.toast('App 已注册');
      void paged.refresh();
    } catch (err) {
      setFormError(errorText(err));
    } finally {
      setSubmitting(false);
    }
  };

  const onManifestFile = async (e: Event & { currentTarget: HTMLInputElement }) => {
    const f = e.currentTarget.files?.[0];
    if (!f)
      return;
    try {
      const text = await f.text();
      setManifest(text);
      try {
        const j = JSON.parse(text) as Record<string, unknown>;
        if (typeof j.slug === 'string')
          setSlug(j.slug);
        if (typeof j.name === 'string')
          setName(j.name);
        if (typeof j.version === 'string')
          setVersion(j.version);
        if (typeof j.description === 'string')
          setDescription(j.description);
        if (typeof j.base_url === 'string')
          setBaseUrl(j.base_url);
        if (typeof j.secret === 'string')
          setSecret(j.secret);
        const td = j.trial_days;
        if (typeof td === 'number')
          setTrialDays(td);
      } catch {
        // 不是 JSON：留在 textarea 里，提交时由后端报错
      }
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      e.currentTarget.value = '';
    }
  };

  // ── 详情 ─────────────────────────────────────────────
  const [detailOpen, setDetailOpen] = createSignal(false);
  const [detail, setDetail] = createSignal<AppDetail | null>(null);
  const [detailTab, setDetailTab] = createSignal<DetailTab>('订阅');
  const [plans, setPlans] = createSignal<AppPlanItem[]>([]);
  const [cfg, setCfg] = createSignal<AppConfigResponse | null>(null);
  const [cfgDraft, setCfgDraft] = createSignal<Record<string, string>>({});
  const [newCfgKey, setNewCfgKey] = createSignal('');
  const [newCfgValue, setNewCfgValue] = createSignal('');
  const [runtime, setRuntime] = createSignal<AppRuntime | null>(null);
  const [logs, setLogs] = createSignal('');
  const [health, setHealth] = createSignal<AppHealth | null>(null);
  const [preflight, setPreflight] = createSignal<AppPreflight | null>(null);
  const [appModules, setAppModules] = createSignal<AppModuleItem[]>([]);
  const [modular, setModular] = createSignal(false);
  const [busy, setBusy] = createSignal(false);

  const refreshDetail = async (slugValue: string) => {
    try {
      const d = await getApp(slugValue);
      setDetail(d);
      setPlans(d.plans ?? []);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const openDetail = async (item: AppItem) => {
    setDetail(null);
    setDetailTab('订阅');
    setCfg(null);
    setRuntime(null);
    setLogs('');
    setHealth(null);
    setDetailOpen(true);
    await refreshDetail(item.slug);
  };

  const loadCfg = async (slugValue: string) => {
    try {
      const c = await getAppConfig(slugValue);
      setCfg(c);
      const draft: Record<string, string> = {};
      for (const v of c.values ?? []) draft[v.key] = v.value;
      setCfgDraft(draft);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const switchTab = async (tab: DetailTab) => {
    setDetailTab(tab);
    const d = detail();
    if (!d)
      return;
    if (tab === '配置')
      await loadCfg(d.slug);
    if (tab === '模块') {
      try {
        const r = await listAppModules(d.slug);
        setAppModules(r.items);
        setModular(r.modular);
      } catch (err) {
        feedback.toast(errorText(err), 'error');
      }
    }
    if (tab === '运行') {
      try {
        setRuntime(await getAppRuntime(d.slug));
      } catch (err) {
        feedback.toast(errorText(err), 'error');
      }
    }
    if (tab === '日志') {
      try {
        setLogs(await getAppLogs(d.slug));
      } catch (err) {
        feedback.toast(errorText(err), 'error');
      }
    }
  };

  const toggleModule = async (m: AppModuleItem) => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await setAppModuleEnabled(d.slug, m.name, !m.enabled);
      feedback.toast(m.enabled ? '已停用模块 ' + m.name : '已启用模块 ' + m.name);
      const r = await listAppModules(d.slug);
      setAppModules(r.items);
      setModular(r.modular);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doSubscribe = async (planCode: string) => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await subscribeApp(d.slug, planCode, 'admin');
      feedback.toast('已开通 / 续费');
      await refreshDetail(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doTrial = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await trialApp(d.slug);
      feedback.toast('已开始试用');
      await refreshDetail(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doCancel = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await cancelApp(d.slug);
      feedback.toast('已取消订阅');
      await refreshDetail(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  // 套餐新增表单
  const [planCode, setPlanCode] = createSignal('');
  const [planTitle, setPlanTitle] = createSignal('');
  const [planPrice, setPlanPrice] = createSignal(0);
  const [planDays, setPlanDays] = createSignal(30);
  const [planModules, setPlanModules] = createSignal('');

  const openEditPlan = (p: AppPlanItem) => {
    setPlanCode(p.code);
    setPlanTitle(p.title);
    setPlanPrice(p.price_cents);
    setPlanDays(p.days);
    setPlanModules(p.modules ?? '');
  };

  const doAddPlan = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await upsertAppPlan(d.slug, {
        code: planCode().trim(),
        title: planTitle().trim(),
        price_cents: Number(planPrice()) || 0,
        days: Number(planDays()) || 30,
        modules: planModules().trim(),
      });
      feedback.toast('套餐已保存');
      setPlanCode('');
      setPlanTitle('');
      await refreshDetail(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doSaveConfig = async (key: string) => {
    const d = detail();
    if (!d)
      return;
    try {
      await setAppConfig(d.slug, key, cfgDraft()[key] ?? '');
      feedback.toast(`已保存 ${key}`);
      await loadCfg(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const doAddConfig = async () => {
    const d = detail();
    if (!d || busy())
      return;
    const key = newCfgKey().trim();
    if (!key)
      return;
    setBusy(true);
    try {
      await setAppConfig(d.slug, key, newCfgValue());
      feedback.toast(`已保存 ${key}`);
      setNewCfgKey('');
      setNewCfgValue('');
      await loadCfg(d.slug);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doStart = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await startApp(d.slug);
      feedback.toast('sidecar 启动中');
      setRuntime(await getAppRuntime(d.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doStop = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await stopApp(d.slug);
      feedback.toast('sidecar 已停止');
      setRuntime(await getAppRuntime(d.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const doHealth = async () => {
    const d = detail();
    if (!d)
      return;
    try {
      setHealth(await getAppHealth(d.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const doPreflight = async () => {
    const d = detail();
    if (!d)
      return;
    try {
      setPreflight(await getAppPreflight(d.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const onUpgradePick = async (e: Event & { currentTarget: HTMLInputElement }) => {
    const d = detail();
    const f = e.currentTarget.files?.[0];
    if (!d || !f)
      return;
    setBusy(true);
    try {
      const res = await upgradeAppPackage(d.slug, f);
      feedback.toast(`已升级 ${res.slug}（${res.files} 文件 / ${res.migrations} 迁移）`);
      e.currentTarget.value = '';
      await refreshDetail(d.slug);
      await paged.refresh();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const onToggleStatus = (item: AppItem) => {
    const disabling = item.status === 'active';
    return feedback.runAction({
      confirm: {
        title: disabling ? '停用 App' : '启用 App',
        message: `确定${disabling ? '停用' : '启用'} App「${item.name}」吗？`,
        danger: disabling,
      },
      action: () => setAppStatus(item.slug, disabling ? 'disabled' : 'active'),
      success: `App「${item.name}」已${disabling ? '停用' : '启用'}`,
      onDone: () => void paged.refresh(),
    });
  };

  const onDelete = (item: AppItem) => {
    return feedback.runAction({
      confirm: {
        title: '删除 App',
        message: `确定删除 App「${item.name}」吗？订阅与凭证不会删除。`,
        danger: true,
      },
      action: () => deleteApp(item.slug),
      success: `App「${item.name}」已删除`,
      onDone: () => void paged.refresh(),
    });
  };

  const columns: Column<AppItem>[] = [
    { key: 'slug', title: 'Slug', render: (a) => <span class="font-mono text-xs">{a.slug}</span> },
    { key: 'name', title: '名称', render: (a) => <span class="font-medium">{a.name}</span> },
    { key: 'version', title: '版本', render: (a) => <span class="text-xs">{a.version}</span> },
    {
      key: 'status',
      title: '状态',
      render: (a) => (
        <span class={`badge badge-sm ${a.status === 'active' ? 'badge-success' : 'badge-ghost'}`}>
          {a.status === 'active' ? '启用' : '停用'}
        </span>
      ),
    },
    {
      key: 'sub',
      title: '订阅',
      render: (a) => (
        <span class="text-xs">
          {a.active ? (a.plan_code || a.subscription_status || '已订阅') : '未订阅'}
        </span>
      ),
    },
    {
      key: 'expires_at',
      title: '到期时间',
      render: (a) => <span class="text-xs text-base-content/70">{a.expires_at ? expiresText(a.expires_at) : '—'}</span>,
    },
  ];

  return (
    <AdminCrudPage
      title="应用（热插拔 App）"
      description="注册 App、配置套餐与订阅、查看运行状态与日志"
      total={paged.total()}
      onCreate={openCreate}
      createLabel="注册 App"
      onRefresh={() => void paged.reload()}
    >
      <div class="flex flex-wrap items-center gap-2 rounded-lg border border-dashed border-base-300 p-2">
        <span class="text-xs text-base-content/60">App 包（zip：manifest.json + migrations/*.sql + sidecar）</span>
        <input
          type="file"
          accept=".zip,application/zip"
          class="file-input file-input-bordered file-input-sm"
          disabled={installBusy()}
          onChange={(e) => void onInstallPackage(e)}
        />
        <span class="text-xs text-base-content/60">{installBusy() ? '安装中…' : '→ 解压到 data/apps/<slug>/ → 跑迁移 → 起 sidecar'}</span>
      </div>
      <DataTable
        columns={columns}
        rows={paged.items()}
        rowKey={(a) => a.id}
        total={paged.total()}
        page={paged.page()}
        totalPages={paged.totalPages()}
        pageSize={paged.pageSize()}
        loading={paged.loading()}
        error={paged.error()}
        emptyText="暂无 App"
        onPageChange={(p) => void paged.reload(p)}
        onPageSizeChange={(size) => paged.setPageSize(size)}
        actions={(a) => (
          <div class="flex gap-1">
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => void openDetail(a)}>
              详情
            </button>
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => void onToggleStatus(a)}>
              {a.status === 'active' ? '停用' : '启用'}
            </button>
            <button type="button" class="btn btn-ghost btn-xs text-error" onClick={() => void onDelete(a)}>
              删除
            </button>
          </div>
        )}
      />

      <FormModal
        open={createOpen()}
        title="注册 App"
        onSubmit={onSubmitCreate}
        onClose={() => setCreateOpen(false)}
        submitting={submitting()}
        error={formError()}
        submitLabel="注册"
        size="lg"
      >
        <div class="grid grid-cols-2 gap-3">
          <label class="form-control">
            <span class="label-text mb-1">Slug（小写字母 / 数字 / - _）</span>
            <input class="input input-bordered input-sm" value={slug()} onInput={(e) => setSlug(e.currentTarget.value)} required />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">名称</span>
            <input class="input input-bordered input-sm" value={name()} onInput={(e) => setName(e.currentTarget.value)} required />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">版本</span>
            <input class="input input-bordered input-sm" value={version()} onInput={(e) => setVersion(e.currentTarget.value)} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">试用天数</span>
            <input type="number" class="input input-bordered input-sm" value={trialDays()} onInput={(e) => setTrialDays(Number(e.currentTarget.value))} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">sidecar base_url</span>
            <input class="input input-bordered input-sm" placeholder="http://127.0.0.1:9100" value={baseUrl()} onInput={(e) => setBaseUrl(e.currentTarget.value)} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">HMAC 密钥</span>
            <input class="input input-bordered input-sm" value={secret()} onInput={(e) => setSecret(e.currentTarget.value)} />
          </label>
        </div>
        <label class="form-control">
          <span class="label-text mb-1">描述</span>
          <input class="input input-bordered input-sm" value={description()} onInput={(e) => setDescription(e.currentTarget.value)} />
        </label>
        <label class="form-control">
          <span class="label-text mb-1">从 manifest.json 读取（自动填 slug/name/version/description/base_url/secret/trial_days）</span>
          <input type="file" accept=".json,application/json" class="file-input file-input-bordered file-input-sm" onChange={(e) => void onManifestFile(e)} />
        </label>
        <label class="form-control">
          <span class="label-text mb-1">manifest（JSON：menus / settings / server / webview_url）</span>
          <textarea class="textarea textarea-bordered textarea-sm font-mono text-xs" rows={6} value={manifest()} onInput={(e) => setManifest(e.currentTarget.value)} />
        </label>
      </FormModal>

      <BaseModal
        open={detailOpen()}
        title={detail() ? `${detail()!.name}（${detail()!.slug}）` : 'App 详情'}
        onClose={() => setDetailOpen(false)}
        size="xl"
      >
        <Show when={detail()} fallback={<p class="text-sm text-base-content/60">加载中…</p>}>
          <div class="space-y-3">
            <Tabs tabs={[...DETAIL_TABS]} active={detailTab()} onChange={(t) => void switchTab(t)} />

            <Show when={detailTab() === '订阅'}>
              <div class="space-y-3">
                <div class="rounded-lg border border-base-300 p-3 text-sm">
                  <Show
                    when={detail()!.subscription}
                    fallback={<span class="text-base-content/60">当前未订阅</span>}
                  >
                    <div class="flex flex-wrap gap-4">
                      <span>状态：<b>{detail()!.subscription!.active ? '生效中' : '已失效'}</b></span>
                      <span>套餐：<b>{detail()!.subscription!.plan_code}</b></span>
                      <span>到期：<b>{expiresText(detail()!.subscription!.expires_at)}</b></span>
                      <Show when={detail()!.subscription!.trial}><span class="badge badge-info badge-sm">试用</span></Show>
                    </div>
                  </Show>
                </div>
                <div class="flex flex-wrap gap-2">
                  <For each={plans()}>
                    {(p) => (
                      <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void doSubscribe(p.code)}>
                        订阅 {p.title || p.code}（{yuan(p.price_cents)} / {p.days} 天）
                      </button>
                    )}
                  </For>
                  <Show when={detail()!.trial_days > 0}>
                    <button type="button" class="btn btn-outline btn-sm" disabled={busy()} onClick={() => void doTrial()}>
                      开始试用（{detail()!.trial_days} 天）
                    </button>
                  </Show>
                  <button type="button" class="btn btn-ghost btn-sm text-error" disabled={busy()} onClick={() => void doCancel()}>
                    取消订阅
                  </button>
                </div>
                <p class="text-xs text-base-content/60">套餐为空？到「套餐」页签新增一个。</p>
              </div>
            </Show>

            <Show when={detailTab() === '套餐'}>
              <div class="space-y-3">
                <table class="table table-sm">
                  <thead>
                    <tr><th>code</th><th>标题</th><th>价格（分）</th><th>天数</th><th>modules</th><th /></tr>
                  </thead>
                  <tbody>
                    <For each={plans()}>
                      {(p) => (
                        <tr>
                          <td class="font-mono">{p.code}</td>
                          <td>{p.title}</td>
                          <td>{p.price_cents}</td>
                          <td>{p.days}</td>
                          <td class="font-mono text-xs">{p.modules ? p.modules : '全部'}</td>
                          <td>
                            <button type="button" class="btn btn-ghost btn-xs" disabled={busy()} onClick={() => void doSubscribe(p.code)}>
                              订阅
                            </button>
                            <button type="button" class="btn btn-ghost btn-xs" onClick={() => openEditPlan(p)}>
                              编辑
                            </button>
                          </td>
                        </tr>
                      )}
                    </For>
                  </tbody>
                </table>
                <div class="flex flex-wrap items-end gap-2">
                  <label class="form-control">
                    <span class="label-text mb-1">code</span>
                    <input class="input input-bordered input-sm w-32" value={planCode()} onInput={(e) => setPlanCode(e.currentTarget.value)} />
                  </label>
                  <label class="form-control">
                    <span class="label-text mb-1">标题</span>
                    <input class="input input-bordered input-sm w-40" value={planTitle()} onInput={(e) => setPlanTitle(e.currentTarget.value)} />
                  </label>
                  <label class="form-control">
                    <span class="label-text mb-1">价格（分）</span>
                    <input type="number" class="input input-bordered input-sm w-28" value={planPrice()} onInput={(e) => setPlanPrice(Number(e.currentTarget.value))} />
                  </label>
                  <label class="form-control">
                    <span class="label-text mb-1">天数</span>
                    <input type="number" class="input input-bordered input-sm w-24" value={planDays()} onInput={(e) => setPlanDays(Number(e.currentTarget.value))} />
                  </label>
                  <label class="form-control">
                    <span class="label-text mb-1">modules（逗号分隔，空=全部）</span>
                    <input class="input input-bordered input-sm w-44" value={planModules()} onInput={(e) => setPlanModules(e.currentTarget.value)} />
                  </label>
                  <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void doAddPlan()}>
                    保存套餐
                  </button>
                </div>
              </div>
            </Show>

            <Show when={detailTab() === '配置'}>
              <Show when={cfg()} fallback={<p class="text-sm text-base-content/60">加载中…</p>}>
                <div class="space-y-3">
                  <Show when={(cfg()!.settings ?? []).length === 0}>
                    <p class="text-xs text-base-content/60">该 App 的 manifest 未声明 settings；可直接添加自定义 key。</p>
                  </Show>
                  <For each={cfg()!.settings ?? []}>
                    {(s) => (
                      <div class="flex items-end gap-2">
                        <label class="form-control flex-1">
                          <span class="label-text mb-1">{s.label || s.key} <span class="font-mono text-xs text-base-content/50">{s.key}</span></span>
                          <input
                            class="input input-bordered input-sm"
                            type={s.type === 'secret' ? 'password' : 'text'}
                            value={cfgDraft()[s.key] ?? ''}
                            onInput={(e) => setCfgDraft({ ...cfgDraft(), [s.key]: e.currentTarget.value })}
                          />
                        </label>
                        <button type="button" class="btn btn-primary btn-sm" onClick={() => void doSaveConfig(s.key)}>保存</button>
                      </div>
                    )}
                  </For>
                  <For each={(cfg()!.values ?? []).filter((v) => !(cfg()!.settings ?? []).some((s) => s.key === v.key))}>
                    {(v) => (
                      <div class="flex items-end gap-2">
                        <label class="form-control flex-1">
                          <span class="label-text mb-1"><span class="font-mono text-xs">{v.key}</span></span>
                          <input
                            class="input input-bordered input-sm"
                            value={cfgDraft()[v.key] ?? ''}
                            onInput={(e) => setCfgDraft({ ...cfgDraft(), [v.key]: e.currentTarget.value })}
                          />
                        </label>
                        <button type="button" class="btn btn-primary btn-sm" onClick={() => void doSaveConfig(v.key)}>保存</button>
                      </div>
                    )}
                  </For>
                  <div class="border-t border-base-200 pt-3">
                    <p class="mb-1 text-xs text-base-content/60">新增自定义配置（manifest 未声明 settings 时可用）</p>
                    <div class="flex items-end gap-2">
                      <label class="form-control w-48">
                        <span class="label-text mb-1">key</span>
                        <input class="input input-bordered input-sm" value={newCfgKey()} onInput={(e) => setNewCfgKey(e.currentTarget.value)} />
                      </label>
                      <label class="form-control flex-1">
                        <span class="label-text mb-1">value</span>
                        <input class="input input-bordered input-sm" value={newCfgValue()} onInput={(e) => setNewCfgValue(e.currentTarget.value)} />
                      </label>
                      <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void doAddConfig()}>添加</button>
                    </div>
                  </div>
                </div>
              </Show>
            </Show>

            <Show when={detailTab() === '模块'}>
              <div class="space-y-3">
                <Show
                  when={modular()}
                  fallback={
                    <p class="text-sm text-base-content/60">
                      该 App 的 manifest 未声明 modules（legacy：隐式单模块，不做 module gate）。
                    </p>
                  }
                >
                  <For each={appModules()}>
                    {(m) => (
                      <div class="flex items-center justify-between rounded-lg border border-base-300 p-2">
                        <div>
                          <span class="font-mono">{m.name}</span>
                          <span class="ml-2 text-sm text-base-content/60">{m.title}</span>
                          <Show when={m.webview_url}>
                            <div class="font-mono text-xs text-base-content/50">{m.webview_url}</div>
                          </Show>
                        </div>
                        <div class="flex items-center gap-2">
                          <span class={m.enabled ? 'badge badge-success badge-sm' : 'badge badge-ghost badge-sm'}>
                            {m.enabled ? '已启用' : '已停用'}
                          </span>
                          <button type="button" class="btn btn-ghost btn-xs" disabled={busy()} onClick={() => void toggleModule(m)}>
                            {m.enabled ? '停用' : '启用'}
                          </button>
                        </div>
                      </div>
                    )}
                  </For>
                </Show>
              </div>
            </Show>

            <Show when={detailTab() === '运行'}>
              <div class="space-y-3">
                <Show when={runtime()} fallback={<p class="text-sm text-base-content/60">加载中…</p>}>
                  <div class="flex flex-wrap gap-4 text-sm">
                    <span>状态：<b>{runtime()!.running ? '运行中' : '未运行'}</b></span>
                    <span>pid：<b>{runtime()!.pid}</b></span>
                    <span>重启次数：<b>{runtime()!.restarts}</b></span>
                  </div>
                  <div class="flex flex-wrap gap-2">
                    <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void doStart()}>启动</button>
                    <button type="button" class="btn btn-ghost btn-sm" disabled={busy()} onClick={() => void doStop()}>停止</button>
                    <button type="button" class="btn btn-outline btn-sm" onClick={() => void doHealth()}>健康检查</button>
                    <button type="button" class="btn btn-outline btn-sm" onClick={() => void doPreflight()}>安装检查</button>
                  </div>
                </Show>
                <Show when={health()}>
                  <div class="rounded-lg border border-base-300 p-3 text-xs font-mono">
                    {health()!.ok ? 'OK' : 'FAIL'} · status={health()!.status} · {health()!.url}
                  </div>
                </Show>
                <Show when={preflight()}>
                  <div class="rounded-lg border border-base-300 p-3 text-xs">
                    <div class="mb-1 font-bold">{preflight()!.ok ? '安装检查通过' : '安装检查未通过'}</div>
                    <ul class="space-y-1">
                      <For each={preflight()!.checks}>
                        {(c) => (
                          <li class={c.ok ? 'text-success' : 'text-error'}>
                            {c.ok ? '✓' : '✗'} <span class="font-mono">{c.name}</span> — {c.detail}
                          </li>
                        )}
                      </For>
                    </ul>
                  </div>
                </Show>
                <label class="form-control">
                  <span class="label-text mb-1 text-xs">升级（上传新版本 zip → 目录切换 → 跑新增迁移 → 重启 sidecar）</span>
                  <input
                    type="file"
                    accept=".zip,application/zip"
                    class="file-input file-input-bordered file-input-sm"
                    disabled={busy()}
                    onChange={(e) => void onUpgradePick(e)}
                  />
                </label>
              </div>
            </Show>

            <Show when={detailTab() === '日志'}>
              <div class="space-y-2">
                <button type="button" class="btn btn-outline btn-xs" onClick={() => void switchTab('日志')}>刷新日志</button>
                <pre class="max-h-80 overflow-auto rounded-lg bg-base-200 p-3 text-xs whitespace-pre-wrap">{logs() || '（暂无日志）'}</pre>
              </div>
            </Show>
          </div>
        </Show>
      </BaseModal>
    </AdminCrudPage>
  );
}

export default Apps;
