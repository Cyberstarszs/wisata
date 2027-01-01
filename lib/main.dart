import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'api.dart';
import 'design.dart';
import 'master.dart';
import 'owner.dart';
import 'operations.dart';
import 'sales.dart';
import 'validation.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
      systemNavigationBarColor: canvas,
      systemNavigationBarIconBrightness: Brightness.dark,
      systemNavigationBarDividerColor: canvas,
    ),
  );
  if (kIsWeb) {
    // The local deployment does not load scanner code from a public CDN.
    MobileScannerPlatform.instance.setWebBarcodeReader(
      WebBarcodeReader.barcodeDetector,
    );
  }
  runApp(const WisataApp());
}

class WisataApp extends StatefulWidget {
  const WisataApp({super.key, this.client});
  final Api? client;
  @override
  State<WisataApp> createState() => _WisataAppState();
}

class _WisataAppState extends State<WisataApp> {
  late final Api api = widget.client ?? Api();
  Session? session;

  @override
  void dispose() {
    if (widget.client == null) api.close();
    super.dispose();
  }

  void signedOut() {
    if (mounted) setState(() => session = null);
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Tiket Wisata',
    debugShowCheckedModeBanner: false,
    theme: wisataTheme(),
    builder: (context, child) {
      final media = MediaQuery.of(context);
      return MediaQuery(
        data: media.copyWith(
          textScaler: TextScaler.noScaling,
        ),
        child: ClipRect(
          child: SizedBox(
            width: media.size.width,
            height: media.size.height,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      );
    },
    home: session == null
        ? LoginPage(api, onLogin: (value) => setState(() => session = value))
        : Workspace(
            key: ValueKey(session!.token),
            session: session!,
            api: api,
            onLogout: signedOut,
            onReconnect: (value) => setState(() => session = value),
          ),
  );
}

class LoginPage extends StatefulWidget {
  const LoginPage(this.api, {super.key, required this.onLogin});
  final Api api;
  final ValueChanged<Session> onLogin;
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final form = GlobalKey<FormState>();
  final user = TextEditingController();
  final password = TextEditingController();
  bool busy = false;
  bool masked = true;
  String? error;

  @override
  void initState() {
    super.initState();
    checkServer();
  }

  Future<void> checkServer() async {
    try {
      await widget.api.checkServer();
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure.message);
    }
  }

  @override
  void dispose() {
    user.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> signIn() async {
    if (busy || !(form.currentState?.validate() ?? false)) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.api.login(user.text.trim(), password.text);
      FocusManager.instance.primaryFocus?.unfocus();
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (mounted) widget.onLogin(result);
    } on Failure catch (failure) {
      if (mounted) {
        setState(() {
          busy = false;
          error = failure.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          error = 'Coba lagi.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compact = size.height < 760 || keyboardOpen;
    return Scaffold(
      backgroundColor: canvas,
      body: Form(
        key: form,
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Column(
                children: [
                  SizedBox(
                    height: keyboardOpen
                        ? 116
                        : (size.height * (compact ? .33 : .38)).clamp(190, 340),
                    child: SafeArea(
                      bottom: false,
                      child: ClipPath(
                        clipper: LoginHeroClipper(),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.asset(
                              'assets/images/login_wisata.jpg',
                              fit: BoxFit.cover,
                              alignment: const Alignment(0, -.32),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    Colors.black.withValues(alpha: .05),
                                    forest.withValues(alpha: .18),
                                    forest.withValues(alpha: .92),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 620),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          20,
                          keyboardOpen ? 10 : (compact ? 20 : 28),
                          20,
                          keyboardOpen ? 12 : 28,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (error == 'Offline') ...[
                              Align(
                                alignment: Alignment.centerRight,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: const Color(0xffeaf2f7),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: const Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 5,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.cloud_off_rounded,
                                          size: 15,
                                          color: muted,
                                        ),
                                        SizedBox(width: 5),
                                        Text(
                                          'Offline',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: muted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                            ],
                            const Text(
                              'Masuk ke akun',
                              style: TextStyle(
                                fontSize: 23,
                                height: 1.2,
                                fontWeight: FontWeight.w800,
                                color: ink,
                              ),
                            ),
                            const SizedBox(height: 5),
                            const Text(
                              'Gunakan akun petugas atau pengelola.',
                              style: TextStyle(color: muted),
                            ),
                            SizedBox(height: compact ? 12 : 18),
                            TextFormField(
                              controller: user,
                              enabled: !busy,
                              autocorrect: false,
                              enableSuggestions: false,
                              autofillHints: const [AutofillHints.username],
                              textInputAction: TextInputAction.next,
                              decoration: const InputDecoration(
                                labelText: 'Nama pengguna',
                                prefixIcon: Icon(Icons.person_outline_rounded),
                              ),
                              validator: (value) =>
                                  value == null || value.trim().isEmpty
                                  ? 'Isi nama pengguna.'
                                  : null,
                            ),
                            SizedBox(height: compact ? 9 : 12),
                            TextFormField(
                              controller: password,
                              enabled: !busy,
                              obscureText: masked,
                              autofillHints: const [AutofillHints.password],
                              onFieldSubmitted: (_) => signIn(),
                              decoration: InputDecoration(
                                labelText: 'Kata sandi',
                                prefixIcon: const Icon(
                                  Icons.lock_outline_rounded,
                                ),
                                suffixIcon: IconButton(
                                  tooltip: masked
                                      ? 'Tampilkan kata sandi'
                                      : 'Sembunyikan kata sandi',
                                  onPressed: () =>
                                      setState(() => masked = !masked),
                                  icon: Icon(
                                    masked
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                  ),
                                ),
                              ),
                              validator: (value) =>
                                  value == null || value.isEmpty
                                  ? 'Isi kata sandi.'
                                  : null,
                            ),
                            if (error != null && error != 'Offline') ...[
                              const SizedBox(height: 8),
                              Notice(
                                'Tidak dapat masuk',
                                error!,
                                kind: 'error',
                              ),
                            ],
                            if (busy) ...[
                              const SizedBox(height: 8),
                              const LinearProgressIndicator(),
                            ],
                            SizedBox(height: compact ? 12 : 16),
                            SizedBox(
                              height: compact ? 50 : 54,
                              child: FilledButton(
                                onPressed: busy ? null : signIn,
                                style: FilledButton.styleFrom(
                                  backgroundColor: emerald,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    if (busy) ...[
                                      const SizedBox.square(
                                        dimension: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                      const SizedBox(width: 9),
                                    ],
                                    Text(
                                      busy ? 'Memeriksa akun…' : 'Masuk',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class LoginHeroClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) => Path()
    ..moveTo(0, 0)
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height - 5)
    ..cubicTo(
      size.width * .68,
      size.height - 52,
      size.width * .33,
      size.height - 12,
      0,
      size.height - 28,
    )
    ..close();

  @override
  bool shouldReclip(covariant LoginHeroClipper oldClipper) => false;
}

class Workspace extends StatefulWidget {
  const Workspace({
    super.key,
    required this.session,
    required this.api,
    required this.onLogout,
    required this.onReconnect,
  });
  final Session session;
  final Api api;
  final VoidCallback onLogout;
  final ValueChanged<Session> onReconnect;
  @override
  State<Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<Workspace> {
  int tab = 0;
  final visitedTabs = <int>{0};
  String period = 'today';
  final scrollKeys = <int, int>{};
  Timer? connectionTimer;

  @override
  void initState() {
    super.initState();
    connectionTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      final wasOffline = widget.api.offlineMode;
      if (widget.api.session?.offline == true) {
        final online = await widget.api.tryOfflineReconnect();
        if (online != null && mounted) {
          widget.onReconnect(online);
          return;
        }
      } else {
        try {
          await widget.api.checkServer();
        } on Failure {
          // Cached reads remain available while the status probe is offline.
        }
      }
      final offlineNow = widget.api.offlineMode;
      if (mounted && wasOffline != offlineNow) {
        setState(() {
          if (wasOffline && !offlineNow) {
            scrollKeys[tab] = (scrollKeys[tab] ?? 0) + 1;
          }
        });
      }
    });
  }

  @override
  void dispose() {
    connectionTimer?.cancel();
    super.dispose();
  }

  void select(int next) {
    if (next == tab) return;
    setState(() {
      tab = next;
      visitedTabs.add(next);
      scrollKeys[next] = (scrollKeys[next] ?? 0) + 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    final role = widget.session.role;
    final destinations = role == Role.owner
        ? const [
            NavigationDestination(
              icon: Icon(Icons.dashboard_outlined),
              selectedIcon: Icon(Icons.dashboard_rounded),
              label: 'Dashboard',
            ),
            NavigationDestination(
              icon: Icon(Icons.receipt_long_outlined),
              selectedIcon: Icon(Icons.receipt_long_rounded),
              label: 'Transaksi',
            ),
            NavigationDestination(
              icon: Icon(Icons.query_stats_outlined),
              selectedIcon: Icon(Icons.query_stats_rounded),
              label: 'Laporan',
            ),
            NavigationDestination(
              icon: Icon(Icons.widgets_outlined),
              selectedIcon: Icon(Icons.widgets_rounded),
              label: 'Master',
            ),
            NavigationDestination(
              icon: Icon(Icons.more_horiz_rounded),
              selectedIcon: Icon(Icons.more_horiz_rounded),
              label: 'Lainnya',
            ),
          ]
        : [
            NavigationDestination(
              icon: Icon(
                role == Role.loket
                    ? Icons.point_of_sale_outlined
                    : Icons.qr_code_scanner_outlined,
              ),
              selectedIcon: Icon(
                role == Role.loket
                    ? Icons.point_of_sale_rounded
                    : Icons.qr_code_scanner_rounded,
              ),
              label: role == Role.loket ? 'Transaksi' : 'Scan',
            ),
            const NavigationDestination(
              icon: Icon(Icons.history_outlined),
              selectedIcon: Icon(Icons.history_rounded),
              label: 'Riwayat',
            ),
            const NavigationDestination(
              icon: Icon(Icons.person_outline_rounded),
              selectedIcon: Icon(Icons.person_rounded),
              label: 'Akun',
            ),
          ];
    final pages = switch (role) {
      Role.loket => [
        SalesPage(api, active: tab == 0, onManageShift: () => select(2)),
        HistoryPage(api, activeKey: scrollKeys[1] ?? 0),
        AccountPage(api, widget.onLogout),
      ],
      Role.validasi => [
        ValidationPage(api, active: tab == 0),
        HistoryPage(api, activeKey: scrollKeys[1] ?? 0),
        AccountPage(api, widget.onLogout),
      ],
      Role.owner => [
        OwnerOverview(
          api,
          period: period,
          activeKey: scrollKeys[0] ?? 0,
          onPeriod: (value) => setState(() => period = value),
          onCamera: () => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => CameraOverview(api, initialPeriod: period),
            ),
          ),
        ),
        HistoryPage(api, activeKey: scrollKeys[1] ?? 0),
        OwnerOverview(
          api,
          period: period,
          activeKey: scrollKeys[2] ?? 0,
          onPeriod: (value) => setState(() => period = value),
          report: true,
          onCamera: () => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => CameraOverview(api, initialPeriod: period),
            ),
          ),
        ),
        const SizedBox.shrink(),
        OwnerMenu(api, widget.onLogout),
      ],
    };
    if (role == Role.owner) {
      pages[3] = MasterPage(api, activeKey: scrollKeys[3] ?? 0);
    }
    final nav = NavigationBar(
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      selectedIndex: tab,
      onDestinationSelected: select,
      destinations: destinations,
    );
    return Scaffold(
      appBar: role == Role.owner
          ? AppBar(
              automaticallyImplyLeading: false,
              toolbarHeight: 52,
              backgroundColor: canvas,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              actions: [
                OwnerNotificationsButton(api: api),
                const SizedBox(width: 8),
              ],
            )
          : null,
      body: Column(
        children: [
          if (widget.api.offlineMode)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(14, 5, 10, 5),
              color: const Color(0xffeaf2f7),
              child: Row(
                children: [
                  const Icon(Icons.cloud_off_rounded, size: 16, color: muted),
                  const SizedBox(width: 6),
                  const Text(
                    'Offline',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: IndexedStack(
              index: tab,
              children: [
                for (var index = 0; index < pages.length; index++)
                  if (visitedTabs.contains(index))
                    pages[index]
                  else
                    const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: CenterBox(child: nav),
    );
  }
}

class CenterBox extends StatelessWidget {
  const CenterBox({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.bottomCenter,
    heightFactor: 1,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 680),
      child: child,
    ),
  );
}
