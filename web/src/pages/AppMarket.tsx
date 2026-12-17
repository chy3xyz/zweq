import { For, Show, createSignal } from 'solid-js';

import {
  deleteMyMarketRating,
  getMarketApp,
  hideMarketRating,
  installMarketApp,
  listMarketApps,
  publishMarketApp,
  rateMarketApp,
  replyMarketRating,
  setMarketPublished,
  uploadMarketPackage,
  type AppMarketDetail,
  type AppMarketItem,
  type AppMarketRating,
} from '#ui/api';
import BaseModal from '#ui/components/BaseModal';
import DataTable, { type Column } from '#ui/components/DataTable';
import FormModal from '#ui/components/FormModal';
import { useFeedback, usePaged } from '#ui/hooks';

const SORTS = [
  { value: 'installs', label: '按安装量' },
  { value: 'rating', label: '按评分' },
  { value: 'newest', label: '最新上架' },
  { value: 'name', label: '按名称' },
];

function errorText(err: unknown) {
  return err instanceof Error ? err.message : '操作失败，请稍后重试';
}

function starsText(n: number) {
  const full = Math.max(0, Math.min(5, Math.round(n)));
  return '★'.repeat(full) + '☆'.repeat(5 - full);
}

function AppMarket() {
  const feedback = useFeedback();
  const [q, setQ] = createSignal('');
  const [category, setCategory] = createSignal('');
  const [sort, setSort] = createSignal('installs');
  const [cats, setCats] = createSignal<string[]>([]);

  const paged = usePaged<AppMarketItem>(
    async (page, pageSize) => {
      const r = await listMarketApps({ q: q(), category: category(), sort: sort(), page, pageSize, includeUnpublished: true });
      setCats(r.categories);
      return { list: r.list, total: r.total, page: r.page };
    },
    20,
    () => [q(), category(), sort()],
  );

  const [detailOpen, setDetailOpen] = createSignal(false);
  const [detail, setDetail] = createSignal<AppMarketDetail | null>(null);
  const [rateStars, setRateStars] = createSignal(5);
  const [rateComment, setRateComment] = createSignal('');
  const [busy, setBusy] = createSignal(false);

  const openDetail = async (item: AppMarketItem) => {
    try {
      const d = await getMarketApp(item.slug);
      setDetail(d);
      setRateStars(d.my_rating?.stars ?? 5);
      setRateComment(d.my_rating?.comment ?? '');
      setDetailOpen(true);
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const submitRating = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      await rateMarketApp(d.item.slug, rateStars(), rateComment());
      feedback.toast('已评 ' + rateStars() + ' 星');
      setDetail(await getMarketApp(d.item.slug));
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  // ── 上架 ─────────────────────────────────────────────
  const [pubOpen, setPubOpen] = createSignal(false);
  const [pubBusy, setPubBusy] = createSignal(false);
  const [pubErr, setPubErr] = createSignal<string | null>(null);
  const [pSlug, setPSlug] = createSignal('');
  const [pName, setPName] = createSignal('');
  const [pSummary, setPSummary] = createSignal('');
  const [pCategory, setPCategory] = createSignal('general');
  const [pAuthor, setPAuthor] = createSignal('');
  const [pVersion, setPVersion] = createSignal('1.0.0');
  const [pDesc, setPDesc] = createSignal('');

  const openPublish = () => {
    setPubErr(null);
    setPubOpen(true);
  };

  const submitPublish = async (e: SubmitEvent) => {
    e.preventDefault();
    if (pubBusy())
      return;
    setPubBusy(true);
    setPubErr(null);
    try {
      await publishMarketApp({
        slug: pSlug().trim(),
        name: pName().trim(),
        summary: pSummary().trim(),
        description: pDesc().trim(),
        category: pCategory().trim() || 'general',
        author: pAuthor().trim(),
        version: pVersion().trim() || '1.0.0',
      });
      setPubOpen(false);
      feedback.toast('已上架 ' + pSlug().trim());
      await paged.reload();
    } catch (err) {
      setPubErr(errorText(err));
    } finally {
      setPubBusy(false);
    }
  };

  // ── 市场安装 / 上传安装包 ──────────────────────────────
  const [pkgBusy, setPkgBusy] = createSignal(false);

  const doMarketInstall = async () => {
    const d = detail();
    if (!d || busy())
      return;
    setBusy(true);
    try {
      const res = await installMarketApp(d.item.slug);
      feedback.toast('已安装 ' + res.slug);
      setDetail(await getMarketApp(d.item.slug));
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setBusy(false);
    }
  };

  const onUploadMarketPackage = async (e: Event & { currentTarget: HTMLInputElement }) => {
    const d = detail();
    const f = e.currentTarget.files?.[0];
    if (!d || !f)
      return;
    setPkgBusy(true);
    try {
      const res = await uploadMarketPackage(d.item.slug, f);
      feedback.toast('安装包已上传（' + res.size + ' 字节）');
      e.currentTarget.value = '';
      setDetail(await getMarketApp(d.item.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    } finally {
      setPkgBusy(false);
    }
  };

  const [replyDrafts, setReplyDrafts] = createSignal<Record<number, string>>({});

  const submitReply = async (id: number) => {
    const d = detail();
    if (!d)
      return;
    try {
      await replyMarketRating(d.item.slug, id, replyDrafts()[id] ?? '');
      feedback.toast('已回复');
      setDetail(await getMarketApp(d.item.slug));
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const toggleHidden = async (r: AppMarketRating) => {
    const d = detail();
    if (!d)
      return;
    try {
      await hideMarketRating(d.item.slug, r.id, !r.hidden);
      feedback.toast(r.hidden ? '已恢复评分' : '已屏蔽评分');
      setDetail(await getMarketApp(d.item.slug));
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const deleteMyRating = async () => {
    const d = detail();
    if (!d)
      return;
    try {
      await deleteMyMarketRating(d.item.slug);
      feedback.toast('已删除我的评分');
      setDetail(await getMarketApp(d.item.slug));
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const togglePublished = async (item: AppMarketItem) => {
    try {
      await setMarketPublished(item.slug, !item.published);
      feedback.toast(item.published ? '已下架 ' + item.slug : '已上架 ' + item.slug);
      await paged.reload();
    } catch (err) {
      feedback.toast(errorText(err), 'error');
    }
  };

  const openEdit = (item: AppMarketItem) => {
    setPubErr(null);
    setPSlug(item.slug);
    setPName(item.name);
    setPSummary(item.summary);
    setPCategory(item.category);
    setPAuthor(item.author);
    setPVersion(item.version);
    setPDesc(item.description);
    setPubOpen(true);
  };

  const columns: Column<AppMarketItem>[] = [
    {
      key: 'name',
      title: '名称',
      render: (a) => (
        <div>
          <div class="font-medium">
            {a.name}
            <Show when={a.installed}>
              <span class="badge badge-success badge-xs ml-1">已安装</span>
            </Show>
          </div>
          <div class="font-mono text-xs text-base-content/50">
            {a.slug} · v{a.version}
          </div>
        </div>
      ),
    },
    {
      key: 'summary',
      title: '简介',
      render: (a) => <span class="text-sm text-base-content/70">{a.summary || a.description || '—'}</span>,
    },
    {
      key: 'category',
      title: '分类',
      render: (a) => <span class="badge badge-ghost badge-sm">{a.category}</span>,
    },
    { key: 'author', title: '作者', render: (a) => <span class="text-xs">{a.author || '—'}</span> },
    {
      key: 'published',
      title: '状态',
      render: (a) => (
        <span class={a.published === false ? 'badge badge-ghost badge-sm' : 'badge badge-success badge-sm'}>
          {a.published === false ? '已下架' : '已上架'}
        </span>
      ),
    },
    { key: 'installs', title: '安装量', render: (a) => <span class="font-mono">{a.installs}</span> },
    {
      key: 'rating',
      title: '评分',
      render: (a) => (
        <span>
          <span class="text-warning">{starsText(a.rating)}</span>
          <span class="ml-1 text-xs text-base-content/60">
            {a.rating_count > 0 ? a.rating.toFixed(1) + ' (' + a.rating_count + ')' : '暂无'}
          </span>
        </span>
      ),
    },
  ];

  return (
    <div class="space-y-4">
      <div>
        <h2 class="text-xl font-semibold">应用市场</h2>
        <p class="text-sm text-base-content/60">
          浏览 / 搜索 / 评分 App；安装量来自真实安装（install 成功后 +1）。
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <input
          class="input input-bordered input-sm w-64"
          placeholder="搜索名称 / 简介 / 描述 / slug"
          value={q()}
          onInput={(e) => setQ(e.currentTarget.value)}
        />
        <select
          class="select select-bordered select-sm"
          value={category()}
          onChange={(e) => setCategory(e.currentTarget.value)}
        >
          <option value="">全部分类</option>
          <For each={cats()}>{(c) => <option value={c}>{c}</option>}</For>
        </select>
        <select
          class="select select-bordered select-sm"
          value={sort()}
          onChange={(e) => setSort(e.currentTarget.value)}
        >
          <For each={SORTS}>{(s) => <option value={s.value}>{s.label}</option>}</For>
        </select>
        <button type="button" class="btn btn-ghost btn-sm" onClick={() => void paged.reload()}>
          刷新
        </button>
        <span class="text-xs text-base-content/50">共 {paged.total()} 条</span>
        <button type="button" class="btn btn-primary btn-sm ml-auto" onClick={openPublish}>
          上架 App
        </button>
      </div>

      <DataTable
        columns={columns}
        rows={paged.items()}
        rowKey={(a) => a.slug}
        total={paged.total()}
        page={paged.page()}
        totalPages={paged.totalPages()}
        pageSize={paged.pageSize()}
        loading={paged.loading()}
        error={paged.error()}
        emptyText="市场上暂无 App"
        onPageChange={(p) => void paged.reload(p)}
        onPageSizeChange={(size) => paged.setPageSize(size)}
        actions={(a) => (
          <div class="flex gap-1">
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => void openDetail(a)}>
              详情 / 评分
            </button>
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => openEdit(a)}>
              编辑
            </button>
            <button type="button" class="btn btn-ghost btn-xs" onClick={() => void togglePublished(a)}>
              {a.published === false ? '上架' : '下架'}
            </button>
          </div>
        )}
      />

      <BaseModal
        open={detailOpen()}
        title={detail() ? detail()!.item.name + '（' + detail()!.item.slug + '）' : '市场详情'}
        onClose={() => setDetailOpen(false)}
        size="lg"
      >
        <Show when={detail()} fallback={<p class="text-sm text-base-content/60">加载中…</p>}>
          <div class="space-y-3">
            <div class="text-sm">
              <div class="text-base-content/70">{detail()!.item.summary || '—'}</div>
              <div class="mt-1 text-xs text-base-content/50">
                v{detail()!.item.version} · {detail()!.item.author || '未知作者'} · {detail()!.item.category} · 安装量{' '}
                {detail()!.item.installs}
              </div>
              <Show when={detail()!.item.description}>
                <p class="mt-2 whitespace-pre-wrap text-xs">{detail()!.item.description}</p>
              </Show>
            </div>

            <div class="rounded-lg border border-base-300 p-3 text-sm">
              <div>
                综合评分：<span class="text-warning">{starsText(detail()!.item.rating)}</span>{' '}
                {detail()!.item.rating_count > 0
                  ? detail()!.item.rating.toFixed(1) + ' / 5（' + detail()!.item.rating_count + ' 人）'
                  : '暂无评分'}
              </div>
              <Show when={detail()!.my_rating}>
                <div class="mt-1 text-xs text-base-content/60">
                  我的评分：{detail()!.my_rating!.stars} 星 · {detail()!.my_rating!.comment || '（无评语）'}
                </div>
              </Show>
            </div>

            <div class="flex flex-wrap items-end gap-2">
              <label class="form-control">
                <span class="label-text mb-1">我的评分</span>
                <select
                  class="select select-bordered select-sm"
                  value={rateStars()}
                  onChange={(e) => setRateStars(Number(e.currentTarget.value))}
                >
                  <For each={[1, 2, 3, 4, 5]}>{(n) => <option value={n}>{n} 星</option>}</For>
                </select>
              </label>
              <label class="form-control flex-1">
                <span class="label-text mb-1">评语（可选）</span>
                <input
                  class="input input-bordered input-sm"
                  value={rateComment()}
                  onInput={(e) => setRateComment(e.currentTarget.value)}
                />
              </label>
              <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void submitRating()}>
                提交评分
              </button>
              <Show when={detail()!.my_rating}>
                <button type="button" class="btn btn-ghost btn-sm text-error" disabled={busy()} onClick={() => void deleteMyRating()}>
                  删除我的评分
                </button>
              </Show>
            </div>

            <div class="flex flex-wrap items-center gap-2 border-t border-base-200 pt-3">
              <Show when={detail()!.item.installed} fallback={
                <button type="button" class="btn btn-primary btn-sm" disabled={busy()} onClick={() => void doMarketInstall()}>
                  安装
                </button>
              }>
                <span class="badge badge-success">已安装</span>
              </Show>
              <label class="form-control">
                <span class="label-text mb-1 text-xs">上传 / 替换安装包（zip）</span>
                <input
                  type="file"
                  accept=".zip,application/zip"
                  class="file-input file-input-bordered file-input-sm"
                  disabled={pkgBusy()}
                  onChange={(e) => void onUploadMarketPackage(e)}
                />
              </label>
            </div>

            <div>
              <div class="mb-1 text-xs text-base-content/60">最近评分</div>
              <Show
                when={detail()!.ratings.length > 0}
                fallback={<p class="text-xs text-base-content/50">还没有评分。</p>}
              >
                <ul class="space-y-1 text-xs">
                  <For each={detail()!.ratings}>
                    {(r) => (
                      <li class={r.hidden ? 'opacity-50' : ''}>
                        <div>
                          <span class="text-warning">{starsText(r.stars)}</span>{' '}
                          <span class="text-base-content/70">{r.comment || '—'}</span>
                          <Show when={r.hidden}>
                            <span class="badge badge-error badge-xs ml-1">已屏蔽</span>
                          </Show>
                        </div>
                        <Show when={r.reply}>
                          <div class="ml-2 text-[11px] text-base-content/60">回复：{r.reply}</div>
                        </Show>
                        <div class="mt-1 flex items-center gap-1">
                          <input
                            class="input input-bordered input-xs flex-1"
                            placeholder="回复…"
                            value={replyDrafts()[r.id] ?? ''}
                            onInput={(e) => setReplyDrafts({ ...replyDrafts(), [r.id]: e.currentTarget.value })}
                          />
                          <button type="button" class="btn btn-ghost btn-xs" onClick={() => void submitReply(r.id)}>
                            回复
                          </button>
                          <button type="button" class="btn btn-ghost btn-xs text-error" onClick={() => void toggleHidden(r)}>
                            {r.hidden ? '恢复' : '屏蔽'}
                          </button>
                        </div>
                      </li>
                    )}
                  </For>
                </ul>
              </Show>
            </div>
          </div>
        </Show>
      </BaseModal>
      <FormModal
        open={pubOpen()}
        title="上架 App"
        onSubmit={(e) => void submitPublish(e)}
        onClose={() => setPubOpen(false)}
        submitting={pubBusy()}
        error={pubErr()}
        submitLabel="上架"
        size="lg"
      >
        <div class="grid grid-cols-2 gap-3">
          <label class="form-control">
            <span class="label-text mb-1">slug</span>
            <input class="input input-bordered input-sm" value={pSlug()} onInput={(e) => setPSlug(e.currentTarget.value)} required />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">名称</span>
            <input class="input input-bordered input-sm" value={pName()} onInput={(e) => setPName(e.currentTarget.value)} required />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">分类</span>
            <input class="input input-bordered input-sm" value={pCategory()} onInput={(e) => setPCategory(e.currentTarget.value)} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">作者</span>
            <input class="input input-bordered input-sm" value={pAuthor()} onInput={(e) => setPAuthor(e.currentTarget.value)} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">版本</span>
            <input class="input input-bordered input-sm" value={pVersion()} onInput={(e) => setPVersion(e.currentTarget.value)} />
          </label>
          <label class="form-control">
            <span class="label-text mb-1">简介</span>
            <input class="input input-bordered input-sm" value={pSummary()} onInput={(e) => setPSummary(e.currentTarget.value)} />
          </label>
        </div>
        <label class="form-control">
          <span class="label-text mb-1">描述</span>
          <textarea class="textarea textarea-bordered textarea-sm" rows={4} value={pDesc()} onInput={(e) => setPDesc(e.currentTarget.value)} />
        </label>
      </FormModal>
    </div>
  );
}

export default AppMarket;
