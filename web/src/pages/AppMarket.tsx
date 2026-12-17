import { For, Show, createSignal } from 'solid-js';

import {
  getMarketApp,
  listMarketApps,
  rateMarketApp,
  type AppMarketDetail,
  type AppMarketItem,
} from '#ui/api';
import BaseModal from '#ui/components/BaseModal';
import DataTable, { type Column } from '#ui/components/DataTable';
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
      const r = await listMarketApps({ q: q(), category: category(), sort: sort(), page, pageSize });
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

  const columns: Column<AppMarketItem>[] = [
    {
      key: 'name',
      title: '名称',
      render: (a) => (
        <div>
          <div class="font-medium">{a.name}</div>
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
          <button type="button" class="btn btn-ghost btn-xs" onClick={() => void openDetail(a)}>
            详情 / 评分
          </button>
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
                      <li>
                        <span class="text-warning">{starsText(r.stars)}</span>{' '}
                        <span class="text-base-content/70">{r.comment || '—'}</span>
                      </li>
                    )}
                  </For>
                </ul>
              </Show>
            </div>
          </div>
        </Show>
      </BaseModal>
    </div>
  );
}

export default AppMarket;
