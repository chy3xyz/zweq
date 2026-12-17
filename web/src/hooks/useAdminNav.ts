import { createMemo, createResource } from 'solid-js';

import { getAdminNav } from '#ui/api/module/query';
import type { AdminNavItem } from '#ui/api/module/types';
import { useAccount } from '#ui/hooks/useAccount';

export type NavGroup = {
  name: string;
  subgroups: {
    name: string;
    items: AdminNavItem[];
  }[];
};

function groupNavItems(items: AdminNavItem[]): NavGroup[] {
  const groups = new Map<string, Map<string, AdminNavItem[]>>();

  for (const item of items) {
    if (!groups.has(item.group)) groups.set(item.group, new Map());
    const subs = groups.get(item.group)!;
    if (!subs.has(item.subgroup)) subs.set(item.subgroup, []);
    subs.get(item.subgroup)!.push(item);
  }

  return [...groups.entries()].map(([name, subs]) => ({
    name,
    subgroups: [...subs.entries()].map(([subName, subItems]) => ({
      name: subName,
      items: subItems.sort((a: AdminNavItem, b: AdminNavItem) => a.order - b.order),
    })),
  }));
}

export function useAdminNav() {
  const [accountState] = useAccount();
  // 没选公众号（如全新实例还没有账号）时 createResource 不会触发 fetcher → 侧栏空。
  // 用 0 兜底让它照常拉「非 account-scoped」菜单（后端缺省 account_id 时也返回这些）。
  const accountId = createMemo(() => accountState.selectedId ?? 0);

  const [nav] = createResource(accountId, (id) => getAdminNav(id > 0 ? id : null));

  const groups = createMemo(() =>
    groupNavItems((nav() ?? []).slice().sort((a: AdminNavItem, b: AdminNavItem) => a.order - b.order)),
  );

  return { nav, groups, loading: () => nav.loading, error: () => nav.error };
}
