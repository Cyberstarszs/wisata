import 'dart:async';
import 'dart:convert';

import 'package:file_saver/file_saver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'api.dart';
import 'design.dart';
import 'master.dart';
import 'operations.dart';

const emptyReportFilters = <String, String>{
  'type': 'all',
  'status': 'all',
  'station': 'all',
  'cashier': 'all',
  'method': 'all',
};

int activeFilterCount(Map<String, String> filters) =>
    filters.values.where((value) => value != 'all').length;

String describeFilters(Json? raw) {
  final f = <String, dynamic>{...emptyReportFilters, ...?raw};
  const types = {
    'all': 'Semua jenis',
    'admission': 'Tiket masuk',
    'parking': 'Parkir',
  };
  const statuses = {
    'all': 'Semua status',
    'paid': 'Lunas',
    'pending': 'Menunggu',
    'failed': 'Gagal',
    'cancelled': 'Dibatalkan',
  };
  const methods = {
    'all': 'Semua metode',
    'tunai': 'Tunai',
    'qris': 'QRIS',
    'transfer': 'Transfer',
  };
  final station = f['station'] == 'all' ? 'Semua loket' : '${f['station']}';
  final cashier = f['cashier'] == 'all' ? 'Semua petugas' : '${f['cashier']}';
  final active = <String>[
    if (f['type'] != 'all') types[f['type']] ?? 'Jenis lain',
    if (f['status'] != 'all') statuses[f['status']] ?? 'Status lain',
    if (f['station'] != 'all') station,
    if (f['cashier'] != 'all') cashier,
    if (f['method'] != 'all') methods[f['method']] ?? 'Metode lain',
  ];
  return active.isEmpty ? 'Semua transaksi' : active.join(' · ');
}

String cameraIntegrationStatus(Json cameras) {
  final sources = (cameras['sources'] as List).cast<Json>();
  final integration = cameras['integration'] as Json?;
  final configured = integration?['configured'] == true;
  if (!configured) {
    return 'Belum dikonfigurasi di server (token kamera belum diatur)';
  }
  if (sources.isEmpty) return 'Terdaftar · belum ada data diterima';
  if (sources.any((source) => source['stale'] == true)) {
    return '${sources.length} sumber · sebagian data lebih dari 30 menit';
  }
  return '${sources.length} sumber · data terkini';
}

class PeriodBar extends StatelessWidget {
  const PeriodBar(this.period, this.onPeriod, {super.key});
  final String period;
  final ValueChanged<String> onPeriod;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    children: [
      for (final item in const [
        ('today', 'Hari ini'),
        ('week', 'Minggu'),
        ('month', 'Bulan'),
      ])
        ChoiceChip(
          label: Text(item.$2),
          selected: period == item.$1,
          onSelected: (_) => onPeriod(item.$1),
        ),
    ],
  );
}

class OwnerOverview extends StatefulWidget {
  const OwnerOverview(
    this.api, {
    super.key,
    required this.period,
    required this.onPeriod,
    required this.onCamera,
    this.report = false,
    this.activeKey = 0,
  });
  final Api api;
  final String period;
  final ValueChanged<String> onPeriod;
  final VoidCallback onCamera;
  final bool report;
  final int activeKey;
  @override
  State<OwnerOverview> createState() => _OwnerOverviewState();
}

class _OwnerOverviewState extends State<OwnerOverview> {
  Map<String, String> filters = Map.of(emptyReportFilters);
  Json facets = const {'stations': <String>[], 'cashiers': <String>[]};
  late Future<(Json, Json, String, List<Json>)> result = load();

  Future<void> configureShiftPin() async {
    final pin = await showDialog<String>(
      context: context,
      builder: (_) => const _OwnerShiftPinDialog(),
    );
    if (pin == null) return;
    try {
      await widget.api.setShiftPin(pin);
      if (!mounted) return;
      setState(() => result = load());
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'PIN disimpan. Sampaikan langsung kepada petugas loket.',
          ),
        ),
      );
    } on Failure catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(failure.message)));
      }
    }
  }

  Future<(Json, Json, String, List<Json>)> load() async {
    final reportPeriod = widget.period;
    final responses = await Future.wait<dynamic>([
      widget.api.summary(
        reportPeriod,
        filters: activeFilterCount(filters) == 0 ? null : filters,
      ),
      if (!widget.report) widget.api.camera(reportPeriod),
      if (!widget.report) widget.api.shiftAlerts(dashboard: true),
      if (!widget.report) widget.api.settings(),
    ]);
    final data = responses[0] as Json;
    facets =
        (data['facets'] as Json?) ??
        const {'stations': <String>[], 'cashiers': <String>[]};
    final cameras = widget.report
        ? const <String, dynamic>{'sources': <Json>[], 'integration': {}}
        : responses[1] as Json;
    final rawAlerts = widget.report
        ? const <Json>[]
        : (responses[2] as List).cast<Json>();
    final pinConfigured =
        !widget.report && (responses[3] as Json)['shiftPinConfigured'] == true;
    final alerts = pinConfigured
        ? rawAlerts
              .where((alert) => (alert['closeFailedAttempts'] as int? ?? 0) < 5)
              .toList()
        : rawAlerts;
    return (data, cameras, DateTime.now().toUtc().toIso8601String(), alerts);
  }

  @override
  void didUpdateWidget(covariant OwnerOverview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.period != widget.period ||
        oldWidget.activeKey != widget.activeKey) {
      setState(() {
        result = load();
      });
    }
  }

  Future<void> openFilter() async {
    final next = await showModalBottomSheet<ReportFilterSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => ReportFilter(filters, facets, period: widget.period),
    );
    if (next != null && mounted) {
      setState(() {
        filters = next.filters;
        result = load();
      });
      if (next.period != widget.period) widget.onPeriod(next.period);
    }
  }

  Widget _reportFilterBar(int active) => Container(
    decoration: const BoxDecoration(
      color: Colors.white,
      border: Border(bottom: BorderSide(color: border)),
    ),
    padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'LAPORAN',
                style: TextStyle(
                  color: muted,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: .7,
                ),
              ),
              Text(
                active == 0 ? 'Semua data' : '$active filter aktif',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: ink,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        FilledButton.tonalIcon(
          onPressed: openFilter,
          icon: const Icon(Icons.tune_rounded, size: 18),
          label: const Text('Filter'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final active = activeFilterCount(filters);
    return Container(
      decoration: widget.report
          ? null
          : const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xffeaf6ff), canvas, Color(0xfff6faff)],
                stops: [0, .32, 1],
              ),
            ),
      child: PageBody(
        title: widget.report ? 'Laporan' : 'Dashboard',
        subtitle: 'Owner · Waktu operasional WIB',
        showHeader: false,
        pinnedTop: widget.report ? _reportFilterBar(active) : null,
        children: [
          queryBody(
            future: result,
            retry: () => setState(() {
              result = load();
            }),
            data: (payload) {
              final (data, cameras, updatedAt, alerts) = payload;
              final range = '${data['from']} – ${data['to']} · WIB';
              final sources = (cameras['sources'] as List).cast<Json>();
              final rows = (data['rows'] as List)
                  .map((row) => Ticket(row as Json))
                  .toList();
              final admissionRows = rows
                  .where((row) => row.paid && row.category == null)
                  .toList();
              final usedPeople = admissionRows
                  .where((row) => row.usedAt != null)
                  .fold<int>(0, (sum, row) => sum + row.quantity);
              final unusedPeople = admissionRows
                  .where((row) => row.usedAt == null)
                  .fold<int>(0, (sum, row) => sum + row.quantity);
              if (!widget.report) {
                return _dashboardContent(
                  data,
                  cameras,
                  updatedAt,
                  rows,
                  range,
                  alerts,
                );
              }
              final trend = (data['trend'] as List).cast<Json>();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Amount('Pendapatan lunas', rupiah(data['income'] as int), ''),
                  const SizedBox(height: 12),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: countCard('Orang', '${data['peopleSold']}'),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: countCard('Masuk', '${data['peopleAdmitted']}'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _RevenueMixCard(
                    admission: data['admissionIncome'] as int,
                    parking: data['parkingIncome'] as int,
                  ),
                  const SizedBox(height: 12),
                  TrendCard(
                    title: 'Pendapatan',
                    unit: 'Rupiah',
                    data: trend,
                    valueKey: 'income',
                    formatValue: shortRupiah,
                    emptyText: 'Belum ada data.',
                    color: forest,
                  ),
                  const SizedBox(height: 12),
                  TrendCard(
                    title: 'Pengunjung',
                    unit: 'Orang tervalidasi',
                    data: trend,
                    valueKey: 'people',
                    formatValue: (value) => '$value',
                    emptyText: 'Belum ada data.',
                    color: emerald,
                  ),
                  const SizedBox(height: 12),
                  if (widget.report) ...[
                    _TransactionStatusChart(data: data),
                    if ((data['vehicles'] as int) > 0) ...[
                      const SizedBox(height: 12),
                      _ParkingCategoryChart(data: data),
                    ],
                  ] else
                    Panel(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          title('Kunjungan'),
                          metric('Transaksi lunas', '${data['transactions']}'),
                          metric(
                            'Tiket',
                            '$usedPeople dipakai · $unusedPeople belum',
                          ),
                          metric(
                            'Parkir tercatat',
                            '${data['vehicles']} kendaraan',
                          ),
                          if ((data['pending'] as int) > 0)
                            metric(
                              'Pembayaran tertunda',
                              '${data['pending']}',
                              foreground: amber,
                            ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 12),
                  if (widget.report)
                    Panel(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          title('Metode bayar'),
                          _PaymentMethodBreakdown(
                            methods: data['methods'] as Json,
                            income: data['income'] as int,
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 12),
                  if (!widget.report)
                    Panel(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          title('CCTV'),
                          Text(
                            cameraIntegrationStatus(cameras),
                            style: const TextStyle(color: muted, fontSize: 13),
                          ),
                          Text(
                            'Update ${timeWib(updatedAt)}',
                            style: const TextStyle(color: muted, fontSize: 12),
                          ),
                          if (sources.isEmpty)
                            metric(
                              cameras['integration']?['configured'] == true
                                  ? 'Belum ada data kamera'
                                  : 'Kamera belum terhubung',
                              '—',
                            ),
                          for (final source in sources.take(6))
                            metric(
                              '${source['source']} · ${source['metric'] == 'people' ? 'orang' : 'kendaraan'} ${source['direction'] == 'in' ? 'masuk' : 'keluar'}${source['stale'] == true ? ' · data lama' : ''}',
                              '${source['total'] ?? '—'}',
                            ),
                          const SizedBox(height: 8),
                          ActionButton(
                            'Lihat CCTV',
                            widget.onCamera,
                            secondary: true,
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 12),
                  if (widget.report)
                    ActionButton(
                      'Rincian',
                      () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(
                          builder: (_) => Scaffold(
                            body: HistoryPage(
                              widget.api,
                              rows: rows,
                              reportPeriod:
                                  '$range\n${describeFilters(data['filters'] as Json?)}',
                            ),
                          ),
                        ),
                      ),
                      secondary: true,
                    ),
                  if (widget.report)
                    ActionButton(
                      'Ekspor CSV',
                      () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(builder: (_) => ExportPage(data)),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _dashboardContent(
    Json data,
    Json cameras,
    String updatedAt,
    List<Ticket> rows,
    String range,
    List<Json> alerts,
  ) {
    final sources = (cameras['sources'] as List).cast<Json>();
    final admissionTransactions = rows
        .where((row) => row.paid && row.category == null)
        .length;
    final parkingTransactions = rows
        .where((row) => row.paid && row.category != null)
        .length;
    final peopleCamera = sources
        .where((row) => row['metric'] == 'people' && row['direction'] == 'in')
        .fold<int>(0, (sum, row) => sum + ((row['total'] as int?) ?? 0));
    final vehicleCamera = sources
        .where((row) => row['metric'] == 'vehicles' && row['direction'] == 'in')
        .fold<int>(0, (sum, row) => sum + ((row['total'] as int?) ?? 0));
    final cameraIntegration = cameras['integration'] as Json?;
    final cameraState = cameraIntegration?['configured'] != true
        ? 'Belum terhubung'
        : sources.isEmpty
        ? 'Menunggu data'
        : sources.any((source) => source['stale'] == true)
        ? 'Data perlu diperbarui'
        : 'Aktif';
    String shiftAlertDetails(Json alert) {
      final opening = alert['openingVariance'] as int?;
      final closing = alert['closingVariance'] as int?;
      final failedCloses = alert['closeFailedAttempts'] as int? ?? 0;
      final details = <String>[
        if (opening != null && opening != 0)
          'Buka ${rupiah(alert['openingCash'] as int)} / ${rupiah(alert['expectedOpeningCash'] as int)}',
        if (closing != null && closing != 0)
          'Tutup ${rupiah(alert['closingCash'] as int)} / ${rupiah(alert['expectedClosingCash'] as int)}',
        if (failedCloses >= 5)
          'Tutup ditolak $failedCloses kali · selisih terakhir ${rupiah(((alert['lastCloseVariance'] as int?) ?? 0).abs())}',
      ];
      return details.join(' · ');
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (alerts.isNotEmpty) ...[
          Panel(
            color: const Color(0xfffff7e8),
            outline: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                title('Peringatan shift'),
                for (final alert in alerts.take(4))
                  metric(
                    '${alert['station']} · ${alert['cashier']}',
                    shiftAlertDetails(alert),
                    foreground: amber,
                  ),
                if (alerts.any(
                  (alert) => (alert['closeFailedAttempts'] as int? ?? 0) >= 5,
                )) ...[
                  const SizedBox(height: 8),
                  ActionButton(
                    'Atur PIN persetujuan Loket',
                    configureShiftPin,
                    secondary: true,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        _DashboardIncomeCard(
          income: data['income'] as int,
          ticketIncome: data['admissionIncome'] as int,
          parkingIncome: data['parkingIncome'] as int,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _DashboardMetricCard(
                label: 'Orang, tiket lunas',
                value: '${data['peopleSold']}',
                icon: Icons.confirmation_number_outlined,
                tint: const Color(0xffe8f4ff),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _DashboardMetricCard(
                label: 'Orang tervalidasi',
                value: '${data['peopleAdmitted']}',
                icon: Icons.how_to_reg_rounded,
                tint: const Color(0xffe9f7f7),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        TrendCard(
          title: 'Pengunjung tervalidasi',
          unit: 'Orang masuk',
          data: (data['trend'] as List).cast<Json>(),
          valueKey: 'people',
          formatValue: (value) => '$value',
          emptyText: 'Belum ada pengunjung tervalidasi.',
          color: emerald,
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: _DashboardCategoryCard(
                label: 'Tiket masuk',
                amount: rupiah(data['admissionIncome'] as int),
                count: '$admissionTransactions transaksi',
                icon: Icons.local_activity_outlined,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _DashboardCategoryCard(
                label: 'Parkir',
                amount: rupiah(data['parkingIncome'] as int),
                count:
                    '$parkingTransactions transaksi · ${data['vehicles']} kendaraan',
                icon: Icons.directions_car_outlined,
              ),
            ),
          ],
        ),
        if ((data['pending'] as int) > 0) ...[
          const SizedBox(height: 16),
          Notice('Menunggu', '${data['pending']} transaksi', kind: 'warning'),
        ],
        const SizedBox(height: 16),
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: title('Transaksi terbaru')),
                  TextButton(
                    onPressed: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => Scaffold(body: HistoryPage(widget.api)),
                      ),
                    ),
                    child: const Text('Lihat semua'),
                  ),
                ],
              ),
              if (rows.isEmpty)
                const Text(
                  'Belum ada transaksi.',
                  style: TextStyle(color: muted),
                )
              else
                for (final row in rows.take(4))
                  _DashboardTransactionTile(row: row),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Panel(
          color: const Color(0xfff7fbff),
          outline: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: const Color(0xffe1f1ff),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(
                      Icons.sensors_rounded,
                      color: forest,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Kamera',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                        Text(
                          cameraState,
                          style: TextStyle(
                            color: cameraState == 'Aktif' ? emerald : muted,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: widget.onCamera,
                    child: const Text('Detail'),
                  ),
                ],
              ),
              const Divider(height: 22),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: _CameraMetric(
                      label: 'Orang masuk',
                      value: peopleCamera == 0 ? '—' : '$peopleCamera',
                    ),
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _CameraMetric(
                        label: 'Kendaraan masuk',
                        value: vehicleCamera == 0 ? '—' : '$vehicleCamera',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.center,
                child: Text(
                  'Update ${timeWib(updatedAt)}',
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DashboardIncomeCard extends StatelessWidget {
  const _DashboardIncomeCard({
    required this.income,
    required this.ticketIncome,
    required this.parkingIncome,
  });
  final int income;
  final int ticketIncome;
  final int parkingIncome;

  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(23),
      gradient: const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xff071827), Color(0xff0b2a45), Color(0xff104a69)],
      ),
      boxShadow: [
        BoxShadow(
          color: const Color(0xff071827).withValues(alpha: .2),
          blurRadius: 22,
          offset: const Offset(0, 10),
        ),
      ],
    ),
    child: Stack(
      children: [
        Positioned(
          top: -82,
          right: -64,
          child: Container(
            width: 210,
            height: 210,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: const Color(0xff6ad7f5).withValues(alpha: .12),
                width: 1.2,
              ),
              gradient: RadialGradient(
                colors: [
                  const Color(0xff36b8df).withValues(alpha: .2),
                  const Color(0xff36b8df).withValues(alpha: .02),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Pendapatan lunas',
                          style: TextStyle(
                            color: Color(0xffb9d9ec),
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 7),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            rupiah(income),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 32,
                              height: 1.16,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -.7,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: const Color(0xff59d1ed).withValues(alpha: .16),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: const Color(0xff78def1).withValues(alpha: .18),
                      ),
                    ),
                    child: const Icon(
                      Icons.waves,
                      color: Color(0xff8de8f6),
                      size: 21,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 17),
              Container(height: 1, color: Colors.white.withValues(alpha: .12)),
              const SizedBox(height: 13),
              Row(
                children: [
                  Expanded(
                    child: _IncomeBreakdown(
                      label: 'Tiket masuk',
                      amount: rupiah(ticketIncome),
                    ),
                  ),
                  Container(width: 1, height: 31, color: Colors.white24),
                  const SizedBox(width: 14),
                  Expanded(
                    child: _IncomeBreakdown(
                      label: 'Parkir',
                      amount: rupiah(parkingIncome),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _IncomeBreakdown extends StatelessWidget {
  const _IncomeBreakdown({required this.label, required this.amount});
  final String label;
  final String amount;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        style: const TextStyle(color: Color(0xffc4e7fc), fontSize: 12),
      ),
      const SizedBox(height: 3),
      Text(
        amount,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w700,
        ),
      ),
    ],
  );
}

class _DashboardMetricCard extends StatelessWidget {
  const _DashboardMetricCard({
    required this.label,
    required this.value,
    required this.icon,
    required this.tint,
  });
  final String label;
  final String value;
  final IconData icon;
  final Color tint;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minHeight: 105),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(19),
      border: Border.all(color: border),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: tint,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: emerald, size: 17),
            ),
            const Spacer(),
            Text(
              value,
              style: const TextStyle(
                color: forest,
                fontSize: 25,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        Text(
          label,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: muted, fontSize: 12, height: 1.25),
        ),
      ],
    ),
  );
}

class _DashboardCategoryCard extends StatelessWidget {
  const _DashboardCategoryCard({
    required this.label,
    required this.amount,
    required this.count,
    required this.icon,
  });
  final String label;
  final String amount;
  final String count;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Panel(
    outline: true,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: emerald, size: 20),
        const SizedBox(height: 9),
        Text(label, style: const TextStyle(color: muted, fontSize: 12)),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            amount,
            style: const TextStyle(
              color: ink,
              fontSize: 17,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        const SizedBox(height: 3),
        Text(
          count,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: muted, fontSize: 11),
        ),
      ],
    ),
  );
}

class _DashboardTransactionTile extends StatelessWidget {
  const _DashboardTransactionTile({required this.row});
  final Ticket row;

  @override
  Widget build(BuildContext context) {
    final isAdmission = row.category == null;
    final color = row.paid ? emerald : amber;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: isAdmission ? const Color(0xffe8f4ff) : mint,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              isAdmission
                  ? Icons.confirmation_number_outlined
                  : Icons.directions_car_outlined,
              color: forest,
              size: 19,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  row.number,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 2),
                Text(
                  '${isAdmission ? 'Tiket masuk' : row.category} · ${row.methodLabel} · ${timeWib(row.createdAt)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                rupiah(row.total),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
              Text(
                row.paymentLabel,
                style: TextStyle(
                  color: color,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CameraMetric extends StatelessWidget {
  const _CameraMetric({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        value,
        style: const TextStyle(
          color: forest,
          fontSize: 20,
          fontWeight: FontWeight.w800,
        ),
      ),
      Text(label, style: const TextStyle(color: muted, fontSize: 11)),
    ],
  );
}

class ReportFilterSelection {
  const ReportFilterSelection(this.filters, this.period);
  final Map<String, String> filters;
  final String period;
}

DateTimeRange _dateRangeForPeriod(String period) {
  final now = DateTime.now().toUtc().add(const Duration(hours: 7));
  final today = DateTime(now.year, now.month, now.day);
  if (period.startsWith('custom/')) {
    final parts = period.split('/');
    if (parts.length == 3) {
      final start = DateTime.tryParse(parts[1]);
      final end = DateTime.tryParse(parts[2]);
      if (start != null && end != null) {
        return DateTimeRange(start: start, end: end);
      }
    }
  }
  final start = switch (period) {
    'week' => today.subtract(Duration(days: today.weekday - 1)),
    'month' => DateTime(today.year, today.month),
    'year' => DateTime(today.year),
    _ => today,
  };
  return DateTimeRange(start: start, end: today);
}

String _dateLabel(DateTimeRange range) {
  String day(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';
  return '${day(range.start)} – ${day(range.end)}';
}

class _ReportDateRange extends StatelessWidget {
  const _ReportDateRange({required this.period, required this.onChanged});
  final String period;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final range = _dateRangeForPeriod(period);
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: () async {
          final today = DateTime.now().toUtc().add(const Duration(hours: 7));
          final picked = await showDateRangePicker(
            context: context,
            firstDate: DateTime(
              today.year,
              today.month,
              today.day,
            ).subtract(const Duration(days: 366)),
            lastDate: DateTime(today.year, today.month, today.day),
            initialDateRange: range,
          );
          if (picked == null || !context.mounted) return;
          String date(DateTime value) =>
              value.toIso8601String().substring(0, 10);
          onChanged('custom/${date(picked.start)}/${date(picked.end)}');
        },
        icon: const Icon(Icons.date_range_rounded),
        label: Text(_dateLabel(range)),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 48),
          alignment: Alignment.centerLeft,
        ),
      ),
    );
  }
}

class ReportFilter extends StatefulWidget {
  const ReportFilter(
    this.initial,
    this.facets, {
    required this.period,
    super.key,
  });
  final Map<String, String> initial;
  final Json facets;
  final String period;
  @override
  State<ReportFilter> createState() => _ReportFilterState();
}

class _ReportFilterState extends State<ReportFilter> {
  late String period = widget.period;
  late String type = widget.initial['type'] ?? 'all';
  late String status = widget.initial['status'] ?? 'all';
  late String station = widget.initial['station'] ?? 'all';
  late String cashier = widget.initial['cashier'] ?? 'all';
  late String method = widget.initial['method'] ?? 'all';

  @override
  Widget build(BuildContext context) {
    final stations = ((widget.facets['stations'] as List?) ?? [])
        .cast<String>()
        .toList();
    final cashiers = ((widget.facets['cashiers'] as List?) ?? [])
        .cast<String>()
        .toList();
    if (station != 'all' && !stations.contains(station)) stations.add(station);
    if (cashier != 'all' && !cashiers.contains(cashier)) cashiers.add(cashier);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Text(
                    'Filter laporan',
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                  ),
                ),
                IconButton.filledTonal(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                  tooltip: 'Tutup filter',
                ),
              ],
            ),
            const SizedBox(height: 12),
            _ReportDateRange(
              period: period,
              onChanged: (value) => setState(() => period = value),
            ),
            const SizedBox(height: 16),
            title('Filter transaksi'),
            _dropdown('Jenis', type, const {
              'all': 'Semua jenis',
              'admission': 'Tiket masuk',
              'parking': 'Parkir',
            }, (value) => setState(() => type = value)),
            _dropdown('Status', status, const {
              'all': 'Semua status',
              'paid': 'Lunas',
              'pending': 'Menunggu',
              'failed': 'Gagal',
              'cancelled': 'Dibatalkan',
            }, (value) => setState(() => status = value)),
            _dropdown('Loket', station, {
              'all': 'Semua loket',
              for (final name in stations) name: name,
            }, (value) => setState(() => station = value)),
            _dropdown('Petugas', cashier, {
              'all': 'Semua petugas',
              for (final name in cashiers) name: name,
            }, (value) => setState(() => cashier = value)),
            _dropdown('Metode bayar', method, const {
              'all': 'Semua metode',
              'tunai': 'Tunai',
              'qris': 'QRIS',
              'transfer': 'Transfer',
            }, (value) => setState(() => method = value)),
            const SizedBox(height: 6),
            ActionButton(
              'Terapkan',
              () => Navigator.pop(
                context,
                ReportFilterSelection({
                  'type': type,
                  'status': status,
                  'station': station,
                  'cashier': cashier,
                  'method': method,
                }, period),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(
                context,
                const ReportFilterSelection(emptyReportFilters, 'today'),
              ),
              child: const Text('Reset'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dropdown(
    String label,
    String value,
    Map<String, String> options,
    ValueChanged<String> onChanged,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: options.containsKey(value) ? value : 'all',
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final entry in options.entries)
          DropdownMenuItem(value: entry.key, child: Text(entry.value)),
      ],
      onChanged: (next) {
        if (next != null) onChanged(next);
      },
    ),
  );
}

class _PaymentMethodBreakdown extends StatelessWidget {
  const _PaymentMethodBreakdown({required this.methods, required this.income});
  final Json methods;
  final int income;

  @override
  Widget build(BuildContext context) {
    const labels = {'tunai': 'Tunai', 'qris': 'QRIS', 'transfer': 'Transfer'};
    const colors = {
      'tunai': Color(0xff0879bd),
      'qris': Color(0xff0b3f68),
      'transfer': Color(0xff52a9d8),
    };
    final entries = labels.entries.toList();
    if (income <= 0) {
      return const Text(
        'Belum ada pembayaran.',
        style: TextStyle(color: muted),
      );
    }
    return Column(
      children: [
        for (var index = 0; index < entries.length; index++) ...[
          if (index > 0) const SizedBox(height: 14),
          Builder(
            builder: (context) {
              final entry = entries[index];
              final amount = methods[entry.key] as int? ?? 0;
              final share = (amount * 100 / income).round();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          entry.value,
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      Text(
                        '${rupiah(amount)} · $share%',
                        style: const TextStyle(
                          color: ink,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: LinearProgressIndicator(
                      value: (amount / income).clamp(0.0, 1.0).toDouble(),
                      minHeight: 7,
                      backgroundColor: border,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        colors[entry.key]!,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ],
    );
  }
}

class _TransactionStatusChart extends StatelessWidget {
  const _TransactionStatusChart({required this.data});
  final Json data;

  @override
  Widget build(BuildContext context) {
    const labels = {
      'paid': 'Lunas',
      'pending': 'Menunggu',
      'failed': 'Gagal',
      'cancelled': 'Dibatalkan',
    };
    const colors = {
      'paid': emerald,
      'pending': amber,
      'failed': red,
      'cancelled': muted,
    };
    final raw = (data['statusCounts'] as Json?) ?? const <String, dynamic>{};
    final counts = {for (final key in labels.keys) key: raw[key] as int? ?? 0};
    final total = counts.values.fold<int>(0, (sum, count) => sum + count);
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title('Status transaksi'),
          if (total == 0)
            const Text(
              'Tidak ada transaksi pada filter ini.',
              style: TextStyle(color: muted),
            )
          else
            for (final key in labels.keys) ...[
              if (key != labels.keys.first) const SizedBox(height: 13),
              _ReportBar(
                label: labels[key]!,
                value: counts[key]!,
                total: total,
                color: colors[key]!,
              ),
            ],
        ],
      ),
    );
  }
}

class _ParkingCategoryChart extends StatelessWidget {
  const _ParkingCategoryChart({required this.data});
  final Json data;

  @override
  Widget build(BuildContext context) {
    final breakdown = (data['parkingBreakdown'] as Json).map(
      (key, value) => MapEntry(key, value as int),
    );
    final total = data['vehicles'] as int;
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title('Kendaraan parkir'),
          for (final entry in breakdown.entries) ...[
            if (entry.key != breakdown.keys.first) const SizedBox(height: 13),
            _ReportBar(
              label: entry.key,
              value: entry.value,
              total: total,
              color: emerald,
              unit: 'kendaraan',
            ),
          ],
        ],
      ),
    );
  }
}

class _ReportBar extends StatelessWidget {
  const _ReportBar({
    required this.label,
    required this.value,
    required this.total,
    required this.color,
    this.unit = 'transaksi',
  });
  final String label;
  final int value;
  final int total;
  final Color color;
  final String unit;

  @override
  Widget build(BuildContext context) {
    final ratio = total == 0 ? 0.0 : (value / total).clamp(0.0, 1.0).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(label)),
            Text(
              '$value $unit · ${(ratio * 100).round()}%',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 7,
            backgroundColor: border,
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }
}

class _RevenueMixCard extends StatelessWidget {
  const _RevenueMixCard({required this.admission, required this.parking});
  final int admission;
  final int parking;

  @override
  Widget build(BuildContext context) {
    final total = admission + parking;
    if (total == 0) {
      return Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            title('Komposisi pendapatan'),
            Text('Belum ada pembayaran.', style: TextStyle(color: muted)),
          ],
        ),
      );
    }
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title('Komposisi pendapatan'),
          _RevenueMixRow(
            label: 'Tiket masuk',
            amount: admission,
            total: total,
            color: forest,
          ),
          const SizedBox(height: 14),
          _RevenueMixRow(
            label: 'Parkir',
            amount: parking,
            total: total,
            color: emerald,
          ),
        ],
      ),
    );
  }
}

class _RevenueMixRow extends StatelessWidget {
  const _RevenueMixRow({
    required this.label,
    required this.amount,
    required this.total,
    required this.color,
  });
  final String label;
  final int amount;
  final int total;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final share = amount / total;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            Text(
              '${rupiah(amount)} · ${(share * 100).round()}%',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: LinearProgressIndicator(
            value: share,
            minHeight: 7,
            backgroundColor: border,
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }
}

Widget countCard(String text, String value) => Panel(
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        value,
        style: const TextStyle(
          fontSize: 28,
          fontWeight: FontWeight.w800,
          color: emerald,
        ),
      ),
      Text(text, style: const TextStyle(fontSize: 13, color: muted)),
    ],
  ),
);

String shortRupiah(int value) {
  return groupThousands('$value');
}

class TrendCard extends StatelessWidget {
  const TrendCard({
    super.key,
    required this.title,
    required this.unit,
    required this.data,
    required this.valueKey,
    required this.formatValue,
    required this.emptyText,
    required this.color,
  });
  final String title;
  final String unit;
  final List<Json> data;
  final String valueKey;
  final String Function(int) formatValue;
  final String emptyText;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final entries = data.length > 6 ? data.sublist(data.length - 6) : data;
    final maxValue = entries.fold<int>(
      1,
      (value, row) =>
          (row[valueKey] as int) > value ? row[valueKey] as int : value,
    );
    final total = entries.fold<int>(
      0,
      (sum, row) => sum + (row[valueKey] as int),
    );
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title == '' ? const SizedBox.shrink() : titleWidget(title),
          Text(
            entries.isEmpty
                ? emptyText
                : title == 'Pengunjung tervalidasi'
                ? unit
                : '$unit · total ${formatValue(total)}',
            style: const TextStyle(color: muted, fontSize: 13),
          ),
          if (entries.isNotEmpty) ...[
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (final row in entries)
                  Expanded(
                    child: Semantics(
                      label:
                          '${row['label']}: ${formatValue(row[valueKey] as int)}',
                      child: Column(
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              formatValue(row[valueKey] as int),
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(height: 5),
                          Container(
                            width: 16,
                            height: (row[valueKey] as int) == 0
                                ? 2
                                : 55 * (row[valueKey] as int) / maxValue,
                            decoration: BoxDecoration(
                              color: color,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            shortChartLabel(row['label'] as String),
                            style: const TextStyle(fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String shortChartLabel(String label) {
    final parts = label.split('-');
    return parts.length == 3 ? '${parts[2]}/${parts[1]}' : label;
  }
}

Widget titleWidget(String text) => Padding(
  padding: const EdgeInsets.only(bottom: 6),
  child: Text(
    text,
    style: const TextStyle(
      fontSize: 16,
      height: 1.25,
      fontWeight: FontWeight.w700,
      color: ink,
    ),
  ),
);

String _cameraAlertTime(Object? value) {
  final parsed = value is String ? DateTime.tryParse(value)?.toLocal() : null;
  if (parsed == null) return '—';
  final day = parsed.day.toString().padLeft(2, '0');
  final month = parsed.month.toString().padLeft(2, '0');
  final hour = parsed.hour.toString().padLeft(2, '0');
  final minute = parsed.minute.toString().padLeft(2, '0');
  return '$day/$month $hour:$minute';
}

class CameraOverview extends StatefulWidget {
  const CameraOverview(this.api, {super.key, this.initialPeriod = 'today'});
  final Api api;
  final String initialPeriod;
  @override
  State<CameraOverview> createState() => _CameraOverviewState();
}

class _CameraOverviewState extends State<CameraOverview> {
  late String period = widget.initialPeriod;
  late Future<Json> counts = widget.api.camera(period);
  void change(String value) => setState(() {
    period = value;
    counts = widget.api.camera(period);
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'CCTV',
      subtitle: 'Monitoring',
      onBack: () => Navigator.pop(context),
      children: [
        Row(
          children: [
            Expanded(child: PeriodBar(period, change)),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              onPressed: () => change(period),
              tooltip: 'Muat ulang',
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        queryBody(
          future: counts,
          retry: () => change(period),
          data: (data) {
            final sources = (data['sources'] as List).cast<Json>();
            final alerts = (data['alerts'] as List? ?? const []).cast<Json>();
            final streams = (data['streams'] as List? ?? const []).cast<Json>();
            final configured = data['integration']?['configured'] == true;
            final grouped = <String, List<Json>>{};
            for (final source in sources) {
              grouped
                  .putIfAbsent(source['source'] as String, () => [])
                  .add(source);
            }
            int? count(String metric) {
              final rows = sources
                  .where(
                    (row) =>
                        row['metric'] == metric && row['direction'] == 'in',
                  )
                  .toList();
              if (rows.isEmpty || rows.any((row) => row['total'] is! int)) {
                return null;
              }
              return rows.fold<int>(
                0,
                (sum, row) => sum + (row['total'] as int),
              );
            }

            final stale = sources.any((source) => source['stale'] == true);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                title('Kamera live'),
                for (final stream in streams) ...[
                  _CameraStreamCard(
                    name: stream['name'] as String? ?? 'Kamera',
                    url: stream['url'] as String?,
                  ),
                  const SizedBox(height: 10),
                ],
                _CameraStatusCard(
                  configured: configured,
                  hasSources: sources.isNotEmpty,
                  stale: stale,
                ),
                if (alerts.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  title('Aktivitas terbaru'),
                  Panel(
                    child: Column(
                      children: [
                        for (final alert in alerts.take(12)) ...[
                          if (alerts.indexOf(alert) > 0)
                            const Divider(height: 16),
                          Row(
                            children: [
                              Icon(
                                alert['category'] == 'Orang'
                                    ? Icons.person_outline_rounded
                                    : alert['category'] == 'Kendaraan'
                                    ? Icons.directions_car_outlined
                                    : Icons.sensors_outlined,
                                color: emerald,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${alert['category'] ?? 'Deteksi'} · ${alert['source'] ?? 'Kamera'}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    Text(
                                      '${alert['eventType'] ?? ''}${alert['objectCount'] is int ? ' · ${alert['objectCount']} objek' : ''}',
                                      style: const TextStyle(
                                        color: muted,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _cameraAlertTime(alert['occurredAt']),
                                style: const TextStyle(
                                  color: muted,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (configured && sources.isNotEmpty) ...[
                  Row(
                    children: [
                      Expanded(
                        child: _CameraCountCard(
                          icon: Icons.people_outline_rounded,
                          label: 'Orang masuk',
                          value: count('people')?.toString() ?? '—',
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _CameraCountCard(
                          icon: Icons.directions_car_outlined,
                          label: 'Kendaraan masuk',
                          value: count('vehicles')?.toString() ?? '—',
                        ),
                      ),
                    ],
                  ),
                  const Padding(
                    padding: EdgeInsets.only(top: 6, bottom: 10),
                    child: Text(
                      'Lintasan, bukan pengunjung unik.',
                      style: TextStyle(color: muted, fontSize: 12),
                    ),
                  ),
                  title('Sumber'),
                  for (final entry in grouped.entries) ...[
                    _CameraSourceCard(name: entry.key, rows: entry.value),
                    const SizedBox(height: 10),
                  ],
                ],
              ],
            );
          },
        ),
      ],
    ),
  );
}

class _CameraStreamCard extends StatefulWidget {
  const _CameraStreamCard({required this.name, required this.url});
  final String name;
  final String? url;

  @override
  State<_CameraStreamCard> createState() => _CameraStreamCardState();
}

class _CameraStreamCardState extends State<_CameraStreamCard> {
  VideoPlayerController? controller;
  VoidCallback? playerListener;
  Timer? retryTimer;
  bool loading = false;
  bool wantsLive = false;
  int retryAttempt = 0;
  String? error;

  Future<void> connect() async {
    final url = widget.url;
    if (url == null || url.isEmpty || loading) return;
    final current = controller;
    if (current?.value.hasError == true) {
      retryTimer?.cancel();
      retryTimer = null;
      wantsLive = true;
      await _discardPlayer(current!);
      if (mounted) await _openStream(url);
      return;
    }
    if (controller?.value.isInitialized == true) {
      final player = controller!;
      if (player.value.isPlaying) {
        await player.pause();
        wantsLive = false;
        retryTimer?.cancel();
        retryTimer = null;
      } else {
        wantsLive = true;
        retryAttempt = 0;
        await player.play();
      }
      if (mounted) setState(() {});
      return;
    }
    if (kIsWeb && url.startsWith('rtsp')) {
      setState(() => error = 'RTSP hanya tersedia di aplikasi Android.');
      return;
    }
    retryTimer?.cancel();
    retryTimer = null;
    retryAttempt = 0;
    wantsLive = true;
    await _openStream(url);
  }

  Future<void> _openStream(String url) async {
    setState(() {
      loading = true;
      error = null;
    });
    final player = VideoPlayerController.networkUrl(Uri.parse(url));
    controller = player;
    void listener() => _watchPlayer(player);
    playerListener = listener;
    player.addListener(listener);
    try {
      await player.initialize();
      if (!mounted || !wantsLive) return;
      await player.setVolume(0);
      await player.setLooping(true);
      await player.play();
    } catch (_) {
      await _discardPlayer(player);
      if (mounted) {
        setState(() => error = 'Stream terputus. Menyambung ulang…');
      }
      _scheduleReconnect(url);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void _watchPlayer(VideoPlayerController player) {
    if (!identical(controller, player) ||
        !wantsLive ||
        retryTimer != null ||
        !player.value.hasError) {
      return;
    }
    final url = widget.url;
    if (url == null || url.isEmpty) return;
    if (mounted) {
      setState(() => error = 'Stream terputus. Menyambung ulang…');
    }
    _scheduleReconnect(url);
  }

  void _scheduleReconnect(String url) {
    if (!mounted || !wantsLive || retryTimer != null) return;
    retryAttempt++;
    final seconds = retryAttempt >= 5 ? 30 : 1 << retryAttempt;
    retryTimer = Timer(Duration(seconds: seconds), () async {
      retryTimer = null;
      final previous = controller;
      controller = null;
      if (previous != null) await _discardPlayer(previous);
      if (mounted && wantsLive) await _openStream(url);
    });
  }

  Future<void> _discardPlayer(VideoPlayerController player) async {
    final listener = playerListener;
    if (listener != null) player.removeListener(listener);
    if (identical(controller, player)) {
      controller = null;
      playerListener = null;
    }
    try {
      await player.dispose();
    } catch (_) {}
  }

  @override
  void dispose() {
    wantsLive = false;
    retryTimer?.cancel();
    final player = controller;
    controller = null;
    final listener = playerListener;
    playerListener = null;
    if (player != null && listener != null) player.removeListener(listener);
    player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = controller;
    final available = widget.url != null && widget.url!.isNotEmpty;
    final initialized = player?.value.isInitialized == true;
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.videocam_outlined, color: emerald, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.name,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              if (initialized)
                IconButton(
                  onPressed: connect,
                  tooltip: player!.value.isPlaying ? 'Jeda' : 'Putar',
                  icon: Icon(
                    player.value.isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: AspectRatio(
              aspectRatio: initialized ? player!.value.aspectRatio : 16 / 9,
              child: ColoredBox(
                color: const Color(0xff10283f),
                child: initialized
                    ? VideoPlayer(player!)
                    : Center(
                        child: loading
                            ? const CircularProgressIndicator(
                                color: Colors.white,
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    available
                                        ? Icons.play_circle_outline_rounded
                                        : Icons.videocam_off_outlined,
                                    color: Colors.white70,
                                    size: 32,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    error ??
                                        (available
                                            ? 'Stream siap dibuka'
                                            : 'Belum dikonfigurasi'),
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 12,
                                    ),
                                  ),
                                  if (available && error == null) ...[
                                    const SizedBox(height: 8),
                                    OutlinedButton.icon(
                                      onPressed: connect,
                                      icon: const Icon(
                                        Icons.play_arrow_rounded,
                                      ),
                                      label: const Text('Lihat live'),
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.white,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CameraStatusCard extends StatelessWidget {
  const _CameraStatusCard({
    required this.configured,
    required this.hasSources,
    required this.stale,
  });
  final bool configured;
  final bool hasSources;
  final bool stale;

  @override
  Widget build(BuildContext context) {
    final (label, detail, color, icon) = !configured
        ? (
            'Belum terhubung',
            'Token kamera belum diatur.',
            amber,
            Icons.link_off_rounded,
          )
        : !hasSources
        ? (
            'Menunggu data',
            'Belum ada kiriman kamera.',
            muted,
            Icons.sensors_rounded,
          )
        : stale
        ? (
            'Perlu diperiksa',
            'Ada sumber yang terlambat.',
            amber,
            Icons.warning_amber_rounded,
          )
        : ('Aktif', 'Data kamera diterima.', emerald, Icons.sensors_rounded);
    return Panel(
      color: const Color(0xfff4f9fd),
      outline: true,
      child: Row(
        children: [
          Icon(icon, color: color, size: 23),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(color: color, fontWeight: FontWeight.w800),
                ),
                Text(
                  detail,
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CameraCountCard extends StatelessWidget {
  const _CameraCountCard({
    required this.icon,
    required this.label,
    required this.value,
  });
  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: emerald, size: 20),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(
            color: forest,
            fontSize: 24,
            fontWeight: FontWeight.w800,
          ),
        ),
        Text(label, style: const TextStyle(color: muted, fontSize: 12)),
      ],
    ),
  );
}

class _CameraSourceCard extends StatelessWidget {
  const _CameraSourceCard({required this.name, required this.rows});
  final String name;
  final List<Json> rows;

  @override
  Widget build(BuildContext context) {
    final intervals = <Json>[];
    for (final row in rows) {
      for (final interval in (row['intervals'] as List).cast<Json>()) {
        intervals.add({
          ...interval,
          'metric': row['metric'],
          'direction': row['direction'],
        });
      }
    }
    intervals.sort(
      (a, b) => DateTime.parse(
        b['end'] as String,
      ).compareTo(DateTime.parse(a['end'] as String)),
    );
    final received =
        rows
            .where((row) => row['receivedAt'] is String)
            .map((row) => row['receivedAt'] as String)
            .toList()
          ..sort((a, b) => DateTime.parse(b).compareTo(DateTime.parse(a)));
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title(name),
          for (var index = 0; index < rows.length; index++) ...[
            if (index > 0) const Divider(height: 18),
            _CameraSourceMetric(row: rows[index]),
          ],
          if (received.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Update ${dateWib(received.first)}',
                style: const TextStyle(color: muted, fontSize: 12),
              ),
            ),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            title: Text('Interval (${intervals.length})'),
            children: [
              if (intervals.isEmpty) const Text('Belum ada interval.'),
              for (final interval in intervals)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${unitFor(interval)} ${interval['direction'] == 'in' ? 'masuk' : 'keluar'}',
                  ),
                  subtitle: Text(
                    '${timeWib(interval['start'] as String)} – ${timeWib(interval['end'] as String)}',
                  ),
                  trailing: Text(
                    '${interval['count']}',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CameraSourceMetric extends StatelessWidget {
  const _CameraSourceMetric({required this.row});
  final Json row;

  @override
  Widget build(BuildContext context) {
    final stale = row['stale'] == true;
    final status = row['status'] as String? ?? 'historical';
    final label = status == 'active'
        ? 'Terkini'
        : stale
        ? 'Lama'
        : 'Riwayat';
    final color = stale
        ? amber
        : status == 'active'
        ? emerald
        : muted;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${unitFor(row)} ${row['direction'] == 'in' ? 'masuk' : 'keluar'}',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              Text(label, style: TextStyle(color: color, fontSize: 12)),
            ],
          ),
        ),
        Text(
          '${row['total'] ?? '—'}',
          style: TextStyle(
            color: color,
            fontSize: 20,
            fontWeight: FontWeight.w800,
          ),
        ),
      ],
    );
  }
}

String unitFor(Json source) =>
    source['metric'] == 'people' ? 'Orang' : 'Kendaraan';

class ExportPage extends StatefulWidget {
  const ExportPage(this.report, {super.key});
  final Json report;
  @override
  State<ExportPage> createState() => _ExportPageState();
}

class _ExportPageState extends State<ExportPage> {
  String? result;
  bool busy = false;
  String get file => 'wisata-${widget.report['from']}_${widget.report['to']}';

  String paymentStatus(Json row) => switch (row['paymentStatus'] as String?) {
    'paid' => 'lunas',
    'failed' => 'gagal',
    'cancelled' => 'dibatalkan',
    _ => row['paidAt'] != null ? 'lunas' : 'menunggu verifikasi',
  };

  String ticketStatus(Json row) {
    if (row['category'] != null) return 'bukti parkir';
    if (row['usedAt'] != null) return 'sudah digunakan';
    return paymentStatus(row) == 'lunas' ? 'belum digunakan' : 'tidak berlaku';
  }

  @override
  Widget build(BuildContext context) {
    final scope = describeFilters(widget.report['filters'] as Json?);
    return Scaffold(
      body: PageBody(
        title: 'Ekspor laporan',
        subtitle: 'CSV · Kompatibel dengan Excel',
        onBack: () => Navigator.pop(context),
        footer: ActionButton(
          busy ? 'Menyiapkan CSV…' : 'Simpan CSV',
          busy ? null : save,
        ),
        children: [
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                title('Cakupan ekspor'),
                Text('${widget.report['from']} – ${widget.report['to']} · WIB'),
                const SizedBox(height: 4),
                Text(
                  'Filter: $scope',
                  style: const TextStyle(color: muted, fontSize: 13),
                ),
                metric(
                  'Pendapatan lunas',
                  rupiah(widget.report['income'] as int),
                ),
                metric(
                  'Orang tervalidasi',
                  '${widget.report['peopleAdmitted']}',
                ),
                metric(
                  'Baris transaksi',
                  '${(widget.report['rows'] as List).length}',
                ),
              ],
            ),
          ),
          const Notice(
            'Definisi kolom',
            'CSV berisi rekap dan transaksi sesuai filter aktif. Nominal hanya menjumlahkan pembayaran lunas; waktu transaksi dan validasi memakai WIB.',
            kind: 'plain',
          ),
          Notice('Nama berkas', '$file.csv', kind: 'plain'),
          if (result != null) Notice('Status ekspor', result!),
        ],
      ),
    );
  }

  Future<void> save() async {
    setState(() {
      busy = true;
      result = null;
    });
    String cell(Object? value) {
      var text = '${value ?? ''}';
      if (RegExp(r'^\s*[=+@\-]').hasMatch(text)) text = "'$text";
      return '"${text.replaceAll('"', '""')}"';
    }

    final now = DateTime.now().toUtc().toIso8601String();
    const columnCount = 12;
    List<Object?> meta(String label, String value) => [
      'meta',
      label,
      value,
      ...List.filled(columnCount - 3, ''),
    ];
    final csv = <List<Object?>>[
      [
        'jenis',
        'referensi',
        'mulai_wib',
        'akhir_wib',
        'nominal_rp',
        'jumlah',
        'satuan',
        'metode_atau_arah',
        'status_pembayaran',
        'status_tiket',
        'waktu_transaksi_wib',
        'waktu_validasi_wib',
      ],
      meta(
        'Periode laporan',
        '${widget.report['from']} – ${widget.report['to']} WIB',
      ),
      meta(
        'Cakupan filter',
        describeFilters(widget.report['filters'] as Json?),
      ),
      meta('Waktu ekspor', timeWib(now)),
      meta(
        'Definisi kolom',
        'jenis: tiket/parkir/rekap/cctv; nominal_rp: nilai transaksi lunas; jumlah: orang/kendaraan/hitungan kamera; status_pembayaran: status dana; status_tiket: status pemakaian tiket masuk',
      ),
      [
        'rekap',
        'Pendapatan lunas',
        widget.report['from'],
        widget.report['to'],
        widget.report['income'],
        widget.report['transactions'],
        'transaksi',
        '',
        'lunas',
        '',
        timeWib(now),
        null,
      ],
      [
        'rekap',
        'Orang tervalidasi',
        widget.report['from'],
        widget.report['to'],
        '',
        widget.report['peopleAdmitted'],
        'orang',
        '',
        '',
        '',
        null,
        null,
      ],
      for (final row in (widget.report['rows'] as List).cast<Json>())
        [
          row['category'] == null ? 'tiket' : 'parkir',
          row['number'],
          widget.report['from'],
          widget.report['to'],
          row['total'],
          row['quantity'],
          row['category'] == null ? 'orang' : 'kendaraan',
          row['method'],
          paymentStatus(row),
          ticketStatus(row),
          timeWib((row['paidAt'] ?? row['createdAt']) as String),
          row['usedAt'] == null ? '' : timeWib(row['usedAt'] as String),
        ],
    ].map((row) => row.map(cell).join(',')).join('\r\n');
    try {
      final path = await FileSaver.instance.saveFile(
        name: file,
        fileExtension: 'csv',
        mimeType: MimeType.csv,
        bytes: Uint8List.fromList(utf8.encode('\uFEFF$csv\r\n')),
      );
      if (mounted) {
        setState(
          () => result = path.isEmpty
              ? 'Berkas dikirim ke pengelola unduhan.'
              : path,
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => result =
              'Tidak dapat menyimpan CSV. Periksa izin atau penyimpanan.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class CorrectionsPage extends StatefulWidget {
  const CorrectionsPage(this.api, {super.key});
  final Api api;
  @override
  State<CorrectionsPage> createState() => _CorrectionsPageState();
}

class _CorrectionsPageState extends State<CorrectionsPage> {
  late Future<List<Json>> records = widget.api.corrections();
  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'Permintaan koreksi',
      subtitle: 'Riwayat',
      onBack: () => Navigator.pop(context),
      children: [
        const Notice(
          'Void & refund nonaktif',
          'Koreksi hanya tercatat. Transaksi tidak berubah.',
        ),
        ActionButton(
          'Muat ulang',
          () => setState(() {
            records = widget.api.corrections();
          }),
          secondary: true,
        ),
        queryBody(
          future: records,
          retry: () => setState(() {
            records = widget.api.corrections();
          }),
          data: (rows) {
            if (rows.isEmpty) {
              return const Notice(
                'Kosong',
                'Belum ada koreksi.',
                kind: 'plain',
              );
            }
            return Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  title('${rows.length} koreksi'),
                  for (final row in rows)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${row['number']}',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        '${row['reason']}\n${dateWib(row['at'] as String)} · ${row['requestedBy']}',
                      ),
                      isThreeLine: true,
                      trailing: Text(
                        '${row['status'] ?? 'dicatat'}',
                        style: const TextStyle(
                          color: amber,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ],
    ),
  );
}

class OwnerMenu extends StatelessWidget {
  const OwnerMenu(this.api, this.onLogout, {super.key});
  final Api api;
  final VoidCallback onLogout;
  @override
  Widget build(BuildContext context) {
    void open(Widget page) =>
        Navigator.push<void>(context, MaterialPageRoute(builder: (_) => page));
    return PageBody(
      title: 'Lainnya',
      subtitle: 'Owner',
      showHeader: false,
      children: [
        _OwnerMenuEntry(
          icon: Icons.videocam_outlined,
          title: 'CCTV',
          subtitle: 'Monitoring',
          onTap: () => open(CameraOverview(api)),
        ),
        _OwnerMenuEntry(
          icon: Icons.fact_check_outlined,
          title: 'Koreksi',
          subtitle: 'Permintaan transaksi',
          onTap: () => open(CorrectionsPage(api)),
        ),
        _OwnerMenuEntry(
          icon: Icons.settings_outlined,
          title: 'Pengaturan',
          subtitle: 'Lokasi & cadangan',
          onTap: () => open(SettingsPage(api)),
        ),
        _OwnerMenuEntry(
          icon: Icons.manage_search_rounded,
          title: 'Audit',
          subtitle: 'Aktivitas',
          onTap: () => open(AuditPage(api)),
        ),
        _OwnerMenuEntry(
          icon: Icons.person_outline_rounded,
          title: 'Akun',
          subtitle: 'Profil & akses',
          onTap: () => open(
            Scaffold(
              body: AccountPage(
                api,
                onLogout,
                back: () => Navigator.pop(context),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _OwnerMenuEntry extends StatelessWidget {
  const _OwnerMenuEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white,
    borderRadius: BorderRadius.circular(18),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: border),
        ),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: const Color(0xffe8f4ff),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, color: forest, size: 21),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: ink,
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(subtitle, style: const TextStyle(color: muted)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: muted),
          ],
        ),
      ),
    ),
  );
}

class _OwnerShiftPinDialog extends StatefulWidget {
  const _OwnerShiftPinDialog();

  @override
  State<_OwnerShiftPinDialog> createState() => _OwnerShiftPinDialogState();
}

class _OwnerShiftPinDialogState extends State<_OwnerShiftPinDialog> {
  final pin = TextEditingController();
  final repeat = TextEditingController();

  @override
  void dispose() {
    pin.dispose();
    repeat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final valid =
        RegExp(r'^\d{6}$').hasMatch(pin.text) && repeat.text == pin.text;
    return AlertDialog(
      title: const Text('PIN persetujuan Loket'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'Petugas memasukkan PIN ini setelah selisih kas melewati toleransi.',
          ),
          const SizedBox(height: 10),
          TextField(
            controller: pin,
            autofocus: true,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(labelText: 'PIN 6 angka'),
            onChanged: (_) => setState(() {}),
          ),
          TextField(
            controller: repeat,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(labelText: 'Ulangi PIN'),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: valid ? () => Navigator.pop(context, pin.text) : null,
          child: const Text('Simpan PIN'),
        ),
      ],
    );
  }
}

class OwnerNotificationsButton extends StatefulWidget {
  const OwnerNotificationsButton({
    super.key,
    required this.api,
    this.onPinConfigured,
  });
  final Api api;
  final VoidCallback? onPinConfigured;

  @override
  State<OwnerNotificationsButton> createState() =>
      _OwnerNotificationsButtonState();
}

class _OwnerNotificationsButtonState extends State<OwnerNotificationsButton> {
  List<Json> alerts = const [];
  Timer? refreshTimer;

  @override
  void initState() {
    super.initState();
    refresh();
    refreshTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => refresh(),
    );
  }

  @override
  void dispose() {
    refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    try {
      final next = await widget.api.shiftAlerts();
      if (mounted) setState(() => alerts = next);
    } on Failure {
      // Keep the last notification count while the local server reconnects.
    }
  }

  Future<void> openNotifications() async {
    final pinConfigured = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) =>
            OwnerNotificationsPage(api: widget.api, initialAlerts: alerts),
      ),
    );
    if (!mounted) return;
    refresh();
    if (pinConfigured == true) widget.onPinConfigured?.call();
  }

  @override
  Widget build(BuildContext context) {
    final count = alerts.length;
    return IconButton(
      tooltip: 'Notifikasi',
      onPressed: openNotifications,
      icon: Badge(
        isLabelVisible: count > 0,
        label: Text(count > 99 ? '99+' : '$count'),
        child: const Icon(Icons.notifications_outlined, color: ink),
      ),
    );
  }
}

class OwnerNotificationsPage extends StatefulWidget {
  const OwnerNotificationsPage({
    super.key,
    required this.api,
    this.initialAlerts = const [],
  });
  final Api api;
  final List<Json> initialAlerts;

  @override
  State<OwnerNotificationsPage> createState() => _OwnerNotificationsPageState();
}

class _OwnerNotificationsPageState extends State<OwnerNotificationsPage> {
  late List<Json> alerts = widget.initialAlerts;
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    if (mounted) {
      setState(() {
        loading = true;
        error = null;
      });
    }
    try {
      final next = await widget.api.shiftAlerts();
      if (mounted) setState(() => alerts = next);
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> configurePin() async {
    final pin = await showDialog<String>(
      context: context,
      builder: (_) => const _OwnerShiftPinDialog(),
    );
    if (pin == null || !mounted) return;
    try {
      await widget.api.setShiftPin(pin);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PIN persetujuan disimpan.')),
        );
        Navigator.of(context).pop(true);
      }
    } on Failure catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(failure.message)));
      }
    }
  }

  String _title(Json alert) {
    final failed = alert['closeFailedAttempts'] as int? ?? 0;
    if (failed >= 5) return 'Tutup shift perlu persetujuan';
    if (alert['closingVariance'] is int) return 'Selisih tutup shift';
    return 'Selisih buka shift';
  }

  String _details(Json alert) {
    final failed = alert['closeFailedAttempts'] as int? ?? 0;
    if (failed >= 5) {
      final variance = ((alert['lastCloseVariance'] as int?) ?? 0).abs();
      return '$failed kali ditolak · selisih terakhir ${rupiah(variance)}';
    }
    final variance =
        ((alert['closingVariance'] ?? alert['openingVariance']) as int? ?? 0)
            .abs();
    return 'Selisih ${rupiah(variance)}';
  }

  @override
  Widget build(BuildContext context) {
    final needsPin = alerts.any(
      (alert) => (alert['closeFailedAttempts'] as int? ?? 0) >= 5,
    );
    return Scaffold(
      backgroundColor: canvas,
      appBar: AppBar(
        title: const Text('Notifikasi'),
        backgroundColor: canvas,
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            tooltip: 'Muat ulang',
            onPressed: loading ? null : refresh,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: loading && alerts.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : error != null && alerts.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: refresh,
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Coba lagi'),
                        ),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: refresh,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 24),
                    children: [
                      if (error != null)
                        const Notice(
                          'Koneksi terputus',
                          'Menampilkan notifikasi terakhir yang tersimpan.',
                          kind: 'warning',
                        ),
                      if (alerts.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 72),
                          child: Column(
                            children: [
                              Icon(
                                Icons.notifications_none_rounded,
                                color: muted,
                                size: 34,
                              ),
                              SizedBox(height: 10),
                              Text(
                                'Belum ada notifikasi',
                                style: TextStyle(
                                  color: ink,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        )
                      else ...[
                        for (final alert in alerts)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Panel(
                              color:
                                  (alert['closeFailedAttempts'] as int? ?? 0) >=
                                      5
                                  ? const Color(0xfffff7e8)
                                  : Colors.white,
                              outline: true,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Icon(
                                    (alert['closeFailedAttempts'] as int? ??
                                                0) >=
                                            5
                                        ? Icons.warning_amber_rounded
                                        : Icons.info_outline_rounded,
                                    color: amber,
                                    size: 21,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          _title(alert),
                                          style: const TextStyle(
                                            color: ink,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          '${alert['station'] ?? 'Loket'} · ${alert['cashier'] ?? 'Petugas'}',
                                          style: const TextStyle(color: muted),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(_details(alert)),
                                        if (alert['lastCloseAttemptAt']
                                            is String) ...[
                                          const SizedBox(height: 3),
                                          Text(
                                            timeWib(
                                              alert['lastCloseAttemptAt']
                                                  as String,
                                            ),
                                            style: const TextStyle(
                                              color: muted,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (needsPin) ...[
                          const SizedBox(height: 4),
                          FilledButton.tonalIcon(
                            onPressed: configurePin,
                            icon: const Icon(Icons.lock_outline_rounded),
                            label: const Text('Atur PIN persetujuan'),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
