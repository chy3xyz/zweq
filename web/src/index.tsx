import {
  Navigate,
  Route,
  Router,
  useLocation,
  useNavigate,
} from '@solidjs/router';
import {
  ErrorBoundary,
  Show,
  Suspense,
  createEffect,
  createMemo,
  type JSX,
  lazy,
} from 'solid-js';
import { render } from 'solid-js/web';

import '#ui/App.css';

import { ROUTE_PATH } from '#ui/constants';
import { ROUTE_PERMISSIONS } from '#ui/constants/navItems';
import { useAuth } from '#ui/hooks';
import { hasPermission } from '#ui/utils/permissions';
import { AuthLayout, MainLayout } from '#ui/layouts';
import { AuthProvider, AccountProvider, FeedbackProvider } from '#ui/providers';

const SignIn = lazy(() => import('#ui/pages/SignIn'));
const SignUp = lazy(() => import('#ui/pages/SignUp'));
const ForgotPassword = lazy(() => import('#ui/pages/ForgotPassword'));
const ResetPassword = lazy(() => import('#ui/pages/ResetPassword'));
const VerifyEmail = lazy(() => import('#ui/pages/VerifyEmail'));
const Roles = lazy(() => import('#ui/pages/Roles'));
const Users = lazy(() => import('#ui/pages/Users'));
const Accounts = lazy(() => import('#ui/pages/Accounts'));
const Rules = lazy(() => import('#ui/pages/Rules'));
const Fans = lazy(() => import('#ui/pages/Fans'));
const Payments = lazy(() => import('#ui/pages/Payments'));
const Modules = lazy(() => import('#ui/pages/Modules'));
const Settings = lazy(() => import('#ui/pages/Settings'));
const Cloud = lazy(() => import('#ui/pages/Cloud'));
const Apps = lazy(() => import('#ui/pages/Apps'));
const AppMarket = lazy(() => import('#ui/pages/AppMarket'));
const Logs = lazy(() => import('#ui/pages/Logs'));
const Materials = lazy(() => import('#ui/pages/Materials'));
const Tasks = lazy(() => import('#ui/pages/Tasks'));
const Files = lazy(() => import('#ui/pages/Files'));
const Tenants = lazy(() => import('#ui/pages/Tenants'));
const Profile = lazy(() => import('#ui/pages/Profile'));
const Dashboard = lazy(() => import('#ui/pages/Dashboard'));
const AuditLogs = lazy(() => import('#ui/pages/AuditLogs'));
const MailTemplates = lazy(() => import('#ui/pages/MailTemplates'));
const AiChat = lazy(() => import('#ui/pages/AiChat'));
const AiAdmin = lazy(() => import('#ui/pages/AiAdmin'));
const Points = lazy(() => import('#ui/pages/Points'));
const Menu = lazy(() => import('#ui/pages/Menu'));
const Checkin = lazy(() => import('#ui/pages/Checkin'));
const LuckyDraw = lazy(() => import('#ui/pages/LuckyDraw'));
const Coupon = lazy(() => import('#ui/pages/Coupon'));
const Vote = lazy(() => import('#ui/pages/Vote'));
const Seckill = lazy(() => import('#ui/pages/Seckill'));
const MemberCard = lazy(() => import('#ui/pages/MemberCard'));
const Distribution = lazy(() => import('#ui/pages/Distribution'));
const Shop = lazy(() => import('#ui/pages/Shop'));
const ShopOrders = lazy(() => import('#ui/pages/ShopOrders'));
const ShopAdmin = lazy(() => import('#ui/pages/ShopAdmin'));
const NotFound = lazy(() => import('#ui/pages/NotFound'));

function BootFallback() {
  return (
    <div class="flex min-h-screen items-center justify-center bg-base-100 text-sm text-base-content/60">
      加载中…
    </div>
  );
}

function Protected(props: { children?: JSX.Element }) {
  const [auth] = useAuth();
  const navigate = useNavigate();

  createEffect(() => {
    if (auth.status === 'unverified') {
      navigate(ROUTE_PATH.signIn, { replace: true });
    }
  });

  return (
    <Show when={auth.status === 'verified'} fallback={<BootFallback />}>
      <MainLayout>{props.children}</MainLayout>
    </Show>
  );
}

/** Redirects users without the required permission away from protected pages. */
function PermissionGate(props: { permission?: string; children?: JSX.Element }) {
  const [auth] = useAuth();
  const navigate = useNavigate();
  const location = useLocation();

  const required = () => props.permission ?? ROUTE_PERMISSIONS[location.pathname];

  createEffect(() => {
    if (auth.status !== 'verified') return;
    const perm = required();
    if (!perm) return;
    const ok =
      auth.user?.admin ||
      hasPermission(auth.user?.permissions, perm);
    if (!ok) {
      navigate(ROUTE_PATH.profile, { replace: true });
    }
  });

  return <>{props.children}</>;
}

function AdminGate(props: { children?: JSX.Element }) {
  return <PermissionGate>{props.children}</PermissionGate>;
}

function Root(props: { children?: JSX.Element }) {
  const location = useLocation();
  const navigate = useNavigate();
  const pathname = createMemo(() => location.pathname);

  createEffect(() => {
    if (pathname() === ROUTE_PATH.root) {
      navigate(ROUTE_PATH.index, { replace: true });
    }
  });

  return (
      <AuthProvider>
        <FeedbackProvider>
        <AccountProvider>
        <ErrorBoundary
        fallback={(err, reset) => (
          <div class="flex min-h-screen flex-col items-center justify-center gap-4 p-6">
            <p class="text-error">页面出错了。</p>
            <pre class="max-w-lg overflow-auto rounded bg-base-200 p-3 text-xs">
              {err instanceof Error ? err.message : String(err)}
            </pre>
            <button type="button" class="btn btn-primary" onClick={reset}>
              重试
            </button>
          </div>
        )}
      >
        <Suspense fallback={<BootFallback />}>{props.children}</Suspense>
      </ErrorBoundary>
        </AccountProvider>
        </FeedbackProvider>
      </AuthProvider>
  );
}

const root = document.getElementById('root');
if (root) {
  render(
    () => (
      <Router root={Root}>
        <Route
          path={ROUTE_PATH.signIn}
          component={() => (
            <AuthLayout>
              <SignIn />
            </AuthLayout>
          )}
        />
        <Route
          path={ROUTE_PATH.signUp}
          component={() => (
            <AuthLayout>
              <SignUp />
            </AuthLayout>
          )}
        />
        <Route
          path={ROUTE_PATH.forgotPassword}
          component={() => (
            <AuthLayout>
              <ForgotPassword />
            </AuthLayout>
          )}
        />
        <Route
          path={ROUTE_PATH.resetPassword}
          component={() => (
            <AuthLayout>
              <ResetPassword />
            </AuthLayout>
          )}
        />
        <Route
          path={ROUTE_PATH.verifyEmail}
          component={() => (
            <AuthLayout>
              <VerifyEmail />
            </AuthLayout>
          )}
        />
        <Route path={ROUTE_PATH.root} component={Protected}>
          <Route
            path={ROUTE_PATH.dashboard}
            component={() => (
              <AdminGate>
                <Dashboard />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.roles}
            component={() => (
              <PermissionGate permission="permission:read">
                <Roles />
              </PermissionGate>
            )}
          />
          <Route
            path={ROUTE_PATH.users}
            component={() => (
              <AdminGate>
                <Users />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.accounts}
            component={() => (
              <AdminGate>
                <Accounts />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.rules}
            component={() => (
              <AdminGate>
                <Rules />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.fans}
            component={() => (
              <AdminGate>
                <Fans />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.payments}
            component={() => (
              <AdminGate>
                <Payments />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.modules}
            component={() => (
              <AdminGate>
                <Modules />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.settings}
            component={() => (
              <AdminGate>
                <Settings />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.cloud}
            component={() => (
              <AdminGate>
                <Cloud />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.apps}
            component={() => (
              <AdminGate>
                <Apps />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.appMarket}
            component={() => (
              <AdminGate>
                <AppMarket />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.logs}
            component={() => (
              <AdminGate>
                <Logs />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.materials}
            component={() => (
              <AdminGate>
                <Materials />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.points}
            component={() => (
              <AdminGate>
                <Points />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.menu}
            component={() => (
              <AdminGate>
                <Menu />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.checkin}
            component={() => (
              <AdminGate>
                <Checkin />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.luckyDraw}
            component={() => (
              <AdminGate>
                <LuckyDraw />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.coupon}
            component={() => (
              <AdminGate>
                <Coupon />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.vote}
            component={() => (
              <AdminGate>
                <Vote />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.seckill}
            component={() => (
              <AdminGate>
                <Seckill />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.memberCard}
            component={() => (
              <AdminGate>
                <MemberCard />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.distribution}
            component={() => (
              <AdminGate>
                <Distribution />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.shop}
            component={() => (
              <PermissionGate permission="shop:read">
                <Shop />
              </PermissionGate>
            )}
          />
          <Route
            path={ROUTE_PATH.shopOrders}
            component={() => (
              <PermissionGate permission="shop:read">
                <ShopOrders />
              </PermissionGate>
            )}
          />
          <Route
            path={ROUTE_PATH.shopAdmin}
            component={() => (
              <PermissionGate permission="shop:write">
                <ShopAdmin />
              </PermissionGate>
            )}
          />
          <Route
            path={ROUTE_PATH.auditLogs}
            component={() => (
              <AdminGate>
                <AuditLogs />
              </AdminGate>
            )}
          />
          <Route path={ROUTE_PATH.aiChat} component={AiChat} />
          <Route
            path={ROUTE_PATH.aiAdmin}
            component={() => (
              <AdminGate>
                <AiAdmin />
              </AdminGate>
            )}
          />
          {/* Alias: legacy /ai/admin path redirects to the canonical /ai-admin. */}
          <Route path="/ai/admin" component={() => <Navigate href={ROUTE_PATH.aiAdmin} />} />
          <Route
            path={ROUTE_PATH.mailTemplates}
            component={() => (
              <AdminGate>
                <MailTemplates />
              </AdminGate>
            )}
          />
          <Route
            path={ROUTE_PATH.tasks}
            component={() => (
              <AdminGate>
                <Tasks />
              </AdminGate>
            )}
          />
          <Route path={ROUTE_PATH.files} component={Files} />
          <Route
            path={ROUTE_PATH.tenants}
            component={() => (
              <AdminGate>
                <Tenants />
              </AdminGate>
            )}
          />
          <Route path={ROUTE_PATH.profile} component={Profile} />
        </Route>
        <Route path="*" component={NotFound} />
      </Router>
    ),
    root,
  );
}
