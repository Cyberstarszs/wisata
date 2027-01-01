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
  late Future<(Json, Json, String)> result = load();

  Future<(Json, Json, String)> load() async {
    final reportPeriod = widget.period;
    final responses = await Future.wait<dynamic>([
      widget.api.summary(
        reportPeriod,
        filters: activeFilterCount(filters) == 0 ? null : filters,
      ),
      if (!widget.report) widget.api.camera(reportPeriod),
    ]);
    final data = responses[0] as Json;
    if (widget.report) {
      data['shiftReports'] = await widget.api.shiftReports(
        data['from'] as String,
        data['to'] as String,
      );
    }
    facets =
        (data['facets'] as Json?) ??
        const {'stations': <String>[], 'cashiers': <String>[]};
    final cameras = widget.report
        ? const <String, dynamic>{'sources': <Json>[], 'integration': {}}
        : responses[1] as Json;
    return (data, cameras, DateTime.now().toUtc().toIso8601String());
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
              final (data, cameras, updatedAt) = payload;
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
                return _dashboardContent(data, cameras, updatedAt, rows, range);
              }
              final trend = (data['trend'] as List).cast<Json>();
              final shiftReports =
                  (data['shiftReports'] as List? ?? const <Json>[])
                      .cast<Json>();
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
                  Panel(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        title('Shift ditutup'),
                        if (shiftReports.isEmpty)
                          const Text(
                            'Belum ada shift ditutup di periode ini.',
                            style: TextStyle(color: muted),
                          )
                        else
                          for (
                            var index = 0;
                            index < shiftReports.length && index < 12;
                            index++
                          ) ...[
                            if (index > 0) const Divider(height: 18),
                            _ShiftReportRow(report: shiftReports[index]),
                          ],
                      ],
                    ),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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

class _ShiftReportRow extends StatelessWidget {
  const _ShiftReportRow({required this.report});
  final Json report;

  @override
  Widget build(BuildContext context) {
    final variance = report['closingVariance'] as int? ?? 0;
    final closedAt = report['closedAt'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${report['id']} · ${report['station']}',
          style: const TextStyle(fontWeight: FontWeight.w700, color: ink),
        ),
        Text(
          '${report['cashier']} · ${closedAt == null ? '—' : timeWib(closedAt)}',
          style: const TextStyle(color: muted, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 16,
          runSpacing: 6,
          children: [
            Text('Kas ${rupiah(report['closingCash'] as int? ?? 0)}'),
            Text('Selisih ${rupiah(variance)}'),
            Text('Pendapatan ${rupiah(report['totalIncome'] as int? ?? 0)}'),
          ],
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

String _cameraDirectionLabel(Object? value) {
  final direction = value?.toString().trim().toLowerCase();
  if (direction == 'in' || direction == 'masuk' || direction == 'entry') {
    return 'Masuk';
  }
  if (direction == 'out' || direction == 'keluar' || direction == 'exit') {
    return 'Keluar';
  }
  return 'Arah belum diketahui';
}

class CameraOverview extends StatefulWidget {
  const CameraOverview(this.api, {super.key, this.initialPeriod = 'today'});
  final Api api;
  final String initialPeriod;
  @override
  State<CameraOverview> createState() => _CameraOverviewState();
}

class _CameraOverviewState extends State<CameraOverview> {
  late String period = switch (widget.initialPeriod) {
    'week' => '7days',
    'month' => '30days',
    _ => widget.initialPeriod,
  };
  String? sourceFilter;
  Json? data;
  bool loading = true;
  bool refreshing = false;
  String? error;
  Timer? refreshTimer;
  String? dataSignature;

  @override
  void initState() {
    super.initState();
    refresh();
    refreshTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && !refreshing) refresh(background: true);
    });
  }

  Future<void> refresh({bool background = false}) async {
    if (refreshing) return;
    refreshing = true;
    if (!background && mounted) {
      setState(() {
        loading = data == null;
        error = null;
      });
    }
    try {
      final result = await widget.api.camera(period, source: sourceFilter);
      final signature = jsonEncode({
        'from': result['from'],
        'to': result['to'],
        'sources': result['sources'],
        'cameras': result['cameras'],
        'alerts': result['alerts'],
        'totals': result['totals'],
        'comparison': result['comparison'],
        'trend': result['trend'],
        'busiest': result['busiest'],
        'testRuns': result['testRuns'],
      });
      if (mounted) {
        if (signature != dataSignature || loading || error != null) {
          setState(() {
            data = result;
            dataSignature = signature;
            error = null;
            loading = false;
          });
        }
      }
    } on Failure catch (e) {
      if (mounted && (error != e.message || loading)) {
        setState(() {
          error = e.message;
          loading = false;
        });
      }
    } catch (_) {
      if (mounted && (error != 'Data CCTV gagal dimuat.' || loading)) {
        setState(() {
          error = 'Data CCTV gagal dimuat.';
          loading = false;
        });
      }
    } finally {
      refreshing = false;
    }
  }

  Future<void> chooseDates() async {
    final today = DateTime.now();
    final range = await showDateRangePicker(
      context: context,
      firstDate: DateTime(today.year - 1),
      lastDate: today,
      initialDateRange: period.startsWith('custom/')
          ? DateTimeRange(
              start: DateTime.parse(period.split('/')[1]),
              end: DateTime.parse(period.split('/')[2]),
            )
          : DateTimeRange(
              start: today.subtract(const Duration(days: 6)),
              end: today,
            ),
    );
    if (range == null) return;
    String iso(DateTime value) =>
        '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
    setState(() => period = 'custom/${iso(range.start)}/${iso(range.end)}');
    refresh();
  }

  @override
  void dispose() {
    refreshTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'CCTV',
      subtitle: 'Monitoring',
      onBack: () => Navigator.pop(context),
      children: [
        Wrap(
          spacing: 7,
          runSpacing: 7,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final item in const [
              ('today', 'Hari ini'),
              ('7days', '7 hari'),
              ('30days', '30 hari'),
            ])
              ChoiceChip(
                label: Text(item.$2),
                selected: period == item.$1,
                onSelected: (_) {
                  setState(() => period = item.$1);
                  refresh();
                },
              ),
            OutlinedButton.icon(
              onPressed: chooseDates,
              icon: const Icon(Icons.date_range_rounded, size: 18),
              label: Text(period.startsWith('custom/') ? 'Rentang' : 'Tanggal'),
            ),
            IconButton.filledTonal(
              onPressed: () => refresh(),
              tooltip: 'Perbarui',
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        if (loading && data == null)
          const Padding(
            padding: EdgeInsets.all(30),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (error != null && data == null)
          Panel(
            child: Column(
              children: [
                Text(error!, style: const TextStyle(color: muted)),
                TextButton(
                  onPressed: () => refresh(),
                  child: const Text('Coba lagi'),
                ),
              ],
            ),
          ),
        if (data != null) _buildData(data!),
      ],
    ),
  );

  Widget _buildData(Json value) {
    final totals = (value['totals'] as Json?) ?? const <String, dynamic>{};
    final cameras = (value['cameras'] as List? ?? const []).cast<Json>();
    final alerts = (value['alerts'] as List? ?? const []).cast<Json>();
    final streams = (value['streams'] as List? ?? const []).cast<Json>();
    final trend = (value['trend'] as List? ?? const []).cast<Json>();
    final comparison =
        (value['comparison'] as Json?) ?? const <String, dynamic>{};
    final choices = cameras;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (choices.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  key: ValueKey(sourceFilter ?? ''),
                  initialValue: sourceFilter ?? '',
                  decoration: const InputDecoration(
                    labelText: 'Kamera',
                    isDense: true,
                  ),
                  items: [
                    const DropdownMenuItem(
                      value: '',
                      child: Text('Semua kamera'),
                    ),
                    for (final camera in choices)
                      DropdownMenuItem(
                        value: camera['source'] as String,
                        child: Text(
                          camera['name'] as String,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (next) {
                    setState(() => sourceFilter = next == '' ? null : next);
                    refresh();
                  },
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                onPressed: manageCameras,
                tooltip: 'Atur kamera',
                icon: const Icon(Icons.tune_rounded),
              ),
            ],
          )
        else
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: manageCameras,
              icon: const Icon(Icons.add_rounded),
              label: const Text('Atur kamera'),
            ),
          ),
        const SizedBox(height: 12),
        title(period == 'today' ? 'Ringkasan hari ini' : 'Ringkasan periode'),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, box) {
            final columns = box.maxWidth < 390
                ? 2
                : box.maxWidth < 700
                ? 3
                : 5;
            const gap = 8.0;
            final width = (box.maxWidth - (columns - 1) * gap) / columns;
            final metrics = <(String, String, IconData)>[
              (
                'Orang masuk',
                '${totals['people'] ?? 0}',
                Icons.people_outline_rounded,
              ),
              (
                'Pengunjung unik (perkiraan)',
                '${totals['uniquePeopleEstimate'] ?? 0}',
                Icons.person_search_outlined,
              ),
              (
                'Kendaraan masuk',
                '${totals['vehicles'] ?? 0}',
                Icons.directions_car_outlined,
              ),
              (
                'Masih di dalam (perkiraan)',
                '${totals['peopleInsideEstimate'] ?? 0}',
                Icons.meeting_room_outlined,
              ),
              (
                'Tiket masuk lunas',
                '${totals['tickets'] ?? 0}',
                Icons.confirmation_number_outlined,
              ),
              (
                'Parkir lunas',
                '${totals['parkingTickets'] ?? 0}',
                Icons.local_parking_rounded,
              ),
              (
                'Pendapatan',
                'Rp${groupThousands('${totals['income'] ?? 0}')}',
                Icons.payments_outlined,
              ),
            ];
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final metric in metrics)
                  SizedBox(
                    width: width,
                    child: _CameraMetricTile(
                      label: metric.$1,
                      value: metric.$2,
                      icon: metric.$3,
                    ),
                  ),
              ],
            );
          },
        ),
        Padding(
          padding: EdgeInsets.only(top: 7, bottom: 4),
          child: Text(
            'Masuk dihitung dari Line Crossing berarah masuk. Deteksi area: orang ${totals['peopleInArea'] ?? 0}, kendaraan ${totals['vehiclesInArea'] ?? 0}. Arah belum diketahui: ${totals['unknownDirection'] ?? 0} event. Orang masuk adalah total lintasan. Pengunjung unik diperkirakan dari kemiripan penampilan foto deteksi tanpa pengenalan wajah: kemungkinan orang sama ${totals['repeatPeople'] ?? 0}, ragu-ragu ${totals['uncertainPeople'] ?? 0}, terperiksa foto ${totals['reidCheckedPeople'] ?? 0}, antre analisis ${totals['reidQueuedPeople'] ?? 0}. Kelompok bersamaan: ${totals['groupEvents'] ?? 0} event/${totals['groupPeople'] ?? 0} orang.${totals['insideWarning'] != null ? ' ${totals['insideWarning']}' : ''}${(totals['qualityWarnings'] as List?)?.isNotEmpty == true ? ' Peringatan kualitas foto: ${(totals['qualityWarnings'] as List).join(', ')}.' : ''}',
            style: const TextStyle(color: muted, fontSize: 12),
          ),
        ),
        const SizedBox(height: 12),
        title(period == 'today' ? 'Deteksi per jam' : 'Tren periode'),
        _CameraBiChart(data: trend, hourly: period == 'today'),
        if (value['busiest'] is Json && period == 'today')
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              'Jam tersibuk ${value['busiest']['label']}',
              style: const TextStyle(color: muted, fontSize: 12),
            ),
          ),
        const SizedBox(height: 12),
        title('Mode uji dosen (indikator periode)'),
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final scenario
                  in ((value['testScenarios'] as List?) ?? const [])
                      .whereType<Json>())
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    '${scenario['name']}: hasil ${scenario['actual'] ?? 0}${scenario['target'] != null ? ' dari target ${scenario['target']}' : ''}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              const Text(
                'Dahua kendaraan: arahkan HTTP Push/Send Command ke /api/camera/dahua/<token-kamera> dengan event tripwire, direction in/out, foto, dan track ID bila tersedia.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        title('Aktivitas terbaru'),
        if (alerts.isEmpty)
          const Panel(
            child: Text(
              'Belum ada aktivitas pada periode ini.',
              style: TextStyle(color: muted),
            ),
          )
        else
          Panel(
            child: Column(
              children: [
                for (var i = 0; i < alerts.length && i < 12; i++) ...[
                  if (i > 0) const Divider(height: 16),
                  Row(
                    children: [
                      Icon(
                        alerts[i]['category'] == 'Orang'
                            ? Icons.person_outline_rounded
                            : alerts[i]['category'] == 'Kendaraan'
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
                              '${alerts[i]['category'] ?? 'Deteksi'} · ${alerts[i]['cameraName'] ?? alerts[i]['source'] ?? 'Kamera'}',
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              '${alerts[i]['eventType'] ?? ''}${alerts[i]['direction'] == null ? (alerts[i]['category'] == 'Garis' ? ' · Arah belum diketahui' : '') : ' · ${_cameraDirectionLabel(alerts[i]['direction'])}'}${alerts[i]['objectCount'] is int ? ' · ${alerts[i]['objectCount']} objek' : ''}${alerts[i]['trackId'] != null ? ' · Track ${alerts[i]['trackId']}' : ''}${alerts[i]['reidStatus'] == 'likely_same' ? ' · Kemungkinan orang yang sama' : alerts[i]['reidStatus'] == 'uncertain' ? ' · Kemiripan ragu-ragu' : alerts[i]['reidStatus'] == 'new' ? ' · Orang baru' : ''}${alerts[i]['reidSimilarity'] is num ? ' · Mirip ${((alerts[i]['reidSimilarity'] as num) * 100).round()}%' : ''}',
                              style: const TextStyle(
                                color: muted,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuButton<String>(
                        tooltip: 'Koreksi kemiripan',
                        onSelected: (decision) async {
                          await widget.api.correctCameraReid(
                            '${alerts[i]['id']}',
                            decision,
                          );
                          refresh();
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                            value: 'same',
                            child: Text('Orang yang sama'),
                          ),
                          PopupMenuItem(
                            value: 'different',
                            child: Text('Orang berbeda'),
                          ),
                        ],
                      ),
                      if (alerts[i]['hasImage'] == true)
                        IconButton(
                          tooltip: 'Lihat foto bukti',
                          icon: const Icon(Icons.image_outlined),
                          onPressed: () => showDialog<void>(
                            context: context,
                            builder: (context) => AlertDialog(
                              title: const Text('Foto bukti deteksi'),
                              content: FutureBuilder<String?>(
                                future: widget.api.cameraImage(
                                  '${alerts[i]['id']}',
                                ),
                                builder: (context, snapshot) {
                                  if (!snapshot.hasData) {
                                    return const SizedBox(
                                      height: 120,
                                      child: Center(
                                        child: CircularProgressIndicator(),
                                      ),
                                    );
                                  }
                                  return Image.memory(
                                    base64Decode(snapshot.data!),
                                  );
                                },
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context),
                                  child: const Text('Tutup'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Text(
                        _cameraAlertTime(alerts[i]['occurredAt']),
                        style: const TextStyle(color: muted, fontSize: 11),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        if (period != 'today') ...[
          const SizedBox(height: 8),
          _CameraMiniTrend(
            title: 'Tiket terjual',
            data: trend,
            firstKey: 'tickets',
            secondKey: 'parking',
            firstLabel: 'Masuk',
            secondLabel: 'Parkir',
            firstColor: const Color(0xff1686c9),
            secondColor: const Color(0xff63a89a),
          ),
          const SizedBox(height: 8),
          _CameraMiniTrend(
            title: 'Pendapatan',
            data: trend,
            firstKey: 'income',
            firstLabel: 'Rp',
            firstColor: const Color(0xff1686c9),
            currency: true,
          ),
        ],
        const SizedBox(height: 16),
        title('Deteksi dan tiket'),
        _CameraComparison(
          people: totals['people'] as int? ?? 0,
          tickets: totals['tickets'] as int? ?? 0,
          vehicles: totals['vehicles'] as int? ?? 0,
          parking: totals['parkingTickets'] as int? ?? 0,
          peopleDifference: comparison['peopleDifference'] as int? ?? 0,
          vehicleDifference: comparison['vehicleDifference'] as int? ?? 0,
          comparison: comparison,
        ),
        const SizedBox(height: 16),
        title('Kamera'),
        if (cameras.isEmpty)
          const Panel(
            child: Text(
              'Belum ada kamera dipetakan. Atur identitas sumber dan perannya.',
              style: TextStyle(color: muted),
            ),
          )
        else
          for (final camera in cameras) ...[
            _CameraBiSource(camera: camera),
            const SizedBox(height: 8),
          ],
        const SizedBox(height: 12),
        title('Uji lapangan'),
        _CameraFieldTestPanel(
          api: widget.api,
          cameras: cameras,
          runs: (value['testRuns'] as List? ?? const []).cast<Json>(),
          onChanged: () => refresh(),
        ),
        if (streams.isNotEmpty) ...[
          const SizedBox(height: 14),
          title('Live'),
          for (final stream in streams) ...[
            _CameraStreamCard(
              name: stream['name'] as String? ?? 'Kamera',
              url: stream['url'] as String?,
            ),
            const SizedBox(height: 10),
          ],
        ],
      ],
    );
  }

  Future<void> manageCameras() async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (_) => _CameraConfigDialog(widget.api),
    );
    if (changed == true) {
      setState(() => sourceFilter = null);
      refresh();
    }
  }
}

class _CameraFieldTestPanel extends StatefulWidget {
  const _CameraFieldTestPanel({
    required this.api,
    required this.cameras,
    required this.runs,
    required this.onChanged,
  });
  final Api api;
  final List<Json> cameras;
  final List<Json> runs;
  final Future<void> Function() onChanged;

  @override
  State<_CameraFieldTestPanel> createState() => _CameraFieldTestPanelState();
}

class _CameraFieldTestPanelState extends State<_CameraFieldTestPanel> {
  bool busy = false;

  Json? get activeRun =>
      widget.runs.where((row) => row['finishedAt'] == null).firstOrNull;

  Future<void> start() async {
    if (busy || widget.cameras.isEmpty) return;
    final setup = await showDialog<Json>(
      context: context,
      builder: (_) => _CameraFieldTestSetup(widget.cameras),
    );
    if (setup == null) return;
    setState(() => busy = true);
    try {
      await widget.api.startCameraTest(
        name: setup['name'] as String,
        source: setup['source'] as String,
        target: setup['target'] as int,
        note: setup['note'] as String? ?? '',
      );
      await widget.onChanged();
    } on Failure catch (e) {
      if (mounted) _showMessage(e.message);
    } catch (_) {
      if (mounted) _showMessage('Uji tidak dapat dimulai.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> finish(Json run) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final result = await widget.api.finishCameraTest(run['id'] as String);
      await widget.onChanged();
      if (mounted) {
        final delta = result['difference'] as int? ?? 0;
        _showMessage(
          'Uji selesai · hasil ${result['result']} · selisih ${delta > 0 ? '+' : ''}$delta',
        );
      }
    } on Failure catch (e) {
      if (mounted) _showMessage(e.message);
    } catch (_) {
      if (mounted) _showMessage('Hasil uji tidak dapat disimpan.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> cancel(Json run) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await widget.api.cancelCameraTest(run['id'] as String);
      await widget.onChanged();
    } on Failure catch (e) {
      if (mounted) _showMessage(e.message);
    } catch (_) {
      if (mounted) _showMessage('Uji tidak dapat dibatalkan.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _showMessage(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  String _time(Object? raw) {
    final parsed = raw is String ? DateTime.tryParse(raw)?.toLocal() : null;
    if (parsed == null) return '—';
    final date =
        '${parsed.day.toString().padLeft(2, '0')}/${parsed.month.toString().padLeft(2, '0')}';
    final time =
        '${parsed.hour.toString().padLeft(2, '0')}:${parsed.minute.toString().padLeft(2, '0')}:${parsed.second.toString().padLeft(2, '0')}';
    return '$date $time';
  }

  @override
  Widget build(BuildContext context) {
    final run = activeRun;
    final history = widget.runs
        .where((row) => row['finishedAt'] != null)
        .toList()
        .reversed
        .take(20)
        .toList();
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (run != null) ...[
            Text(
              run['name'] as String? ?? 'Uji berjalan',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 3),
            Text(
              'Target ${run['target']} · ${run['source']} · mulai ${_time(run['startedAt'])}',
              style: const TextStyle(color: muted, fontSize: 12),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: busy ? null : () => finish(run),
              icon: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.stop_circle_outlined),
              label: const Text('Selesai & hitung'),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: busy ? null : () => cancel(run),
                child: const Text('Batalkan uji'),
              ),
            ),
          ] else ...[
            const Text(
              'Mulai uji sebelum melintas. Hasil dihitung dari event masuk yang diterima selama uji.',
              style: TextStyle(color: muted, fontSize: 12),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: busy || widget.cameras.isEmpty ? null : start,
                icon: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow_rounded),
                label: const Text('Mulai uji'),
              ),
            ),
          ],
          if (history.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Divider(),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Table(
                defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                columnWidths: const {
                  0: FixedColumnWidth(210),
                  1: FixedColumnWidth(62),
                  2: FixedColumnWidth(66),
                  3: FixedColumnWidth(62),
                  4: FixedColumnWidth(142),
                  5: FixedColumnWidth(170),
                },
                children: [
                  const TableRow(
                    children: [
                      _TestTableCell('Uji', header: true),
                      _TestTableCell('Target', header: true),
                      _TestTableCell('Hasil', header: true),
                      _TestTableCell('Selisih', header: true),
                      _TestTableCell('Mulai–selesai', header: true),
                      _TestTableCell('Catatan', header: true),
                    ],
                  ),
                  for (final item in history)
                    TableRow(
                      children: [
                        _TestTableCell('${item['name']}\n${item['source']}'),
                        _TestTableCell('${item['target']}'),
                        _TestTableCell(
                          item['status'] == 'cancelled'
                              ? 'Batal'
                              : '${item['result']}',
                        ),
                        _TestTableCell(
                          item['status'] == 'cancelled'
                              ? '—'
                              : '${(item['difference'] as int? ?? 0) > 0 ? '+' : ''}${item['difference'] ?? 0}',
                        ),
                        _TestTableCell(
                          '${_time(item['startedAt'])}\n${_time(item['finishedAt'])}',
                        ),
                        _TestTableCell(
                          (item['note'] as String?)?.isEmpty == true
                              ? '—'
                              : item['note'] as String? ?? '—',
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ] else
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Belum ada hasil uji.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }
}

class _TestTableCell extends StatelessWidget {
  const _TestTableCell(this.text, {this.header = false});
  final String text;
  final bool header;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: header ? FontWeight.w700 : FontWeight.w500,
        color: header ? ink : muted,
      ),
    ),
  );
}

class _CameraFieldTestSetup extends StatefulWidget {
  const _CameraFieldTestSetup(this.cameras);
  final List<Json> cameras;
  @override
  State<_CameraFieldTestSetup> createState() => _CameraFieldTestSetupState();
}

class _CameraFieldTestSetupState extends State<_CameraFieldTestSetup> {
  static const scenarios = <(String, int)>[
    ('10 orang satu per satu', 10),
    ('2 orang melewati garis', 2),
    ('1 orang diam sebelum garis', 0),
    ('Orang keluar', 0),
    ('Bersamaan 2 orang', 2),
    ('Bersamaan 3 orang', 3),
    ('Bersamaan 4 orang', 4),
    ('Uji batas berikutnya', 5),
  ];
  late String name = scenarios.first.$1;
  late String source = widget.cameras.first['source'] as String;
  late final TextEditingController target = TextEditingController(
    text: '${scenarios.first.$2}',
  );
  late final TextEditingController note = TextEditingController();

  @override
  void dispose() {
    target.dispose();
    note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Mulai uji lapangan'),
    content: SizedBox(
      width: 430,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              initialValue: name,
              decoration: const InputDecoration(labelText: 'Skenario'),
              items: [
                for (final item in scenarios)
                  DropdownMenuItem(value: item.$1, child: Text(item.$1)),
              ],
              onChanged: (value) {
                if (value == null) return;
                setState(() {
                  name = value;
                  target.text =
                      '${scenarios.firstWhere((item) => item.$1 == value).$2}';
                });
              },
            ),
            DropdownButtonFormField<String>(
              initialValue: source,
              decoration: const InputDecoration(labelText: 'Kamera'),
              items: [
                for (final camera in widget.cameras)
                  DropdownMenuItem(
                    value: camera['source'] as String,
                    child: Text(
                      '${camera['name']} · ${camera['role'] == 'people' ? 'Manusia' : 'Kendaraan'}',
                    ),
                  ),
              ],
              onChanged: (value) {
                if (value != null) setState(() => source = value);
              },
            ),
            TextField(
              controller: target,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Target objek'),
            ),
            TextField(
              controller: note,
              maxLines: 2,
              maxLength: 240,
              decoration: const InputDecoration(labelText: 'Catatan'),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Batal'),
      ),
      FilledButton(
        onPressed: () {
          final value = int.tryParse(target.text);
          if (value == null) return;
          Navigator.pop(context, {
            'name': name,
            'source': source,
            'target': value,
            'note': note.text.trim(),
          });
        },
        child: const Text('Mulai'),
      ),
    ],
  );
}

class _CameraMetricTile extends StatelessWidget {
  const _CameraMetricTile({
    required this.label,
    required this.value,
    required this.icon,
  });
  final String label, value;
  final IconData icon;
  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: emerald, size: 19),
        const SizedBox(height: 8),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 23,
              fontWeight: FontWeight.w800,
              color: forest,
            ),
          ),
        ),
        const SizedBox(height: 3),
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: muted),
          maxLines: 2,
        ),
      ],
    ),
  );
}

class _CameraBiChart extends StatelessWidget {
  const _CameraBiChart({required this.data, required this.hourly});
  final List<Json> data;
  final bool hourly;

  @override
  Widget build(BuildContext context) {
    var maxValue = 1;
    for (final row in data) {
      maxValue = maxValue > (row['people'] as int? ?? 0)
          ? maxValue
          : row['people'] as int? ?? 0;
      maxValue = maxValue > (row['vehicles'] as int? ?? 0)
          ? maxValue
          : row['vehicles'] as int? ?? 0;
    }
    final empty = data.every(
      (row) =>
          (row['people'] as int? ?? 0) == 0 &&
          (row['vehicles'] as int? ?? 0) == 0,
    );
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              _LegendDot(color: Color(0xff1686c9), label: 'Orang'),
              SizedBox(width: 14),
              _LegendDot(color: Color(0xff63a89a), label: 'Kendaraan'),
            ],
          ),
          const SizedBox(height: 12),
          if (empty)
            const SizedBox(
              height: 95,
              child: Center(
                child: Text(
                  'Belum ada deteksi pada periode ini.',
                  style: TextStyle(color: muted),
                ),
              ),
            )
          else
            SizedBox(
              height: 132,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (var i = 0; i < data.length; i++)
                      SizedBox(
                        width: hourly ? 27 : 38,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    _bar(
                                      data[i]['people'] as int? ?? 0,
                                      maxValue,
                                      const Color(0xff1686c9),
                                    ),
                                    const SizedBox(width: 2),
                                    _bar(
                                      data[i]['vehicles'] as int? ?? 0,
                                      maxValue,
                                      const Color(0xff63a89a),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 5),
                            Text(
                              hourly
                                  ? (i % 3 == 0
                                        ? '${data[i]['label']}'.substring(0, 2)
                                        : '')
                                  : '${data[i]['label']}'.substring(8),
                              style: const TextStyle(fontSize: 9, color: muted),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _bar(int value, int max, Color color) => Container(
    width: 7,
    height: value == 0 ? 2 : 82 * value / max,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(3),
    ),
  );
}

class _CameraMiniTrend extends StatelessWidget {
  const _CameraMiniTrend({
    required this.title,
    required this.data,
    required this.firstKey,
    required this.firstLabel,
    required this.firstColor,
    this.secondKey,
    this.secondLabel,
    this.secondColor = const Color(0xff63a89a),
    this.currency = false,
  });
  final String title, firstKey, firstLabel;
  final String? secondKey, secondLabel;
  final Color firstColor, secondColor;
  final List<Json> data;
  final bool currency;

  @override
  Widget build(BuildContext context) {
    var maxValue = 1;
    for (final row in data) {
      final value = row[firstKey] as int? ?? 0;
      if (value > maxValue) maxValue = value;
      final other = row[secondKey] as int? ?? 0;
      if (other > maxValue) maxValue = other;
    }
    final total = data.fold<int>(
      0,
      (sum, row) => sum + (row[firstKey] as int? ?? 0),
    );
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: titleWidget(title)),
              Text(
                currency ? 'Rp${groupThousands('$total')}' : '$total',
                style: const TextStyle(fontWeight: FontWeight.w700, color: ink),
              ),
            ],
          ),
          Row(
            children: [
              _LegendDot(color: firstColor, label: firstLabel),
              if (secondKey != null) ...[
                const SizedBox(width: 12),
                _LegendDot(color: secondColor, label: secondLabel ?? ''),
              ],
            ],
          ),
          const SizedBox(height: 10),
          if (data.every(
            (row) =>
                (row[firstKey] as int? ?? 0) == 0 &&
                (row[secondKey] as int? ?? 0) == 0,
          ))
            const SizedBox(
              height: 50,
              child: Center(
                child: Text('Belum ada data.', style: TextStyle(color: muted)),
              ),
            )
          else
            SizedBox(
              height: 72,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (final row in data)
                      SizedBox(
                        width: 38,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    _miniBar(
                                      row[firstKey] as int? ?? 0,
                                      maxValue,
                                      firstColor,
                                    ),
                                    if (secondKey != null) ...[
                                      const SizedBox(width: 2),
                                      _miniBar(
                                        row[secondKey] as int? ?? 0,
                                        maxValue,
                                        secondColor,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${row['label']}'.substring(8),
                              style: const TextStyle(fontSize: 9, color: muted),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _miniBar(int value, int max, Color color) => Container(
    width: 7,
    height: value == 0 ? 2 : 48 * value / max,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(3),
    ),
  );
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 5),
      Text(label, style: const TextStyle(color: muted, fontSize: 12)),
    ],
  );
}

class _CameraComparison extends StatelessWidget {
  const _CameraComparison({
    required this.people,
    required this.tickets,
    required this.vehicles,
    required this.parking,
    required this.peopleDifference,
    required this.vehicleDifference,
    required this.comparison,
  });
  final int people, tickets, vehicles, parking;
  final int peopleDifference, vehicleDifference;
  final Json comparison;
  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      children: [
        _line(
          'Orang · tiket masuk',
          people,
          tickets,
          peopleDifference,
          comparison['peopleRatio'],
        ),
        const Divider(height: 18),
        _line(
          'Kendaraan · tiket parkir',
          vehicles,
          parking,
          vehicleDifference,
          comparison['vehicleRatio'],
        ),
      ],
    ),
  );
  Widget _line(
    String label,
    int detected,
    int sold,
    int difference,
    Object? ratio,
  ) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
            Text(
              'Deteksi $detected · terjual $sold · selisih ${difference > 0 ? '+' : ''}$difference',
              style: const TextStyle(color: muted, fontSize: 12),
            ),
          ],
        ),
      ),
      Text(
        ratio is num ? '${(ratio * 100).toStringAsFixed(0)}%' : '—',
        style: const TextStyle(fontWeight: FontWeight.w700, color: ink),
      ),
    ],
  );
}

class _CameraBiSource extends StatelessWidget {
  const _CameraBiSource({required this.camera});
  final Json camera;
  @override
  Widget build(BuildContext context) {
    final stale = camera['status'] == 'stale';
    final inactive = camera['status'] == 'inactive';
    final color = stale
        ? amber
        : inactive
        ? muted
        : emerald;
    final role = camera['role'] == 'people' ? 'Manusia' : 'Kendaraan';
    return Panel(
      child: Row(
        children: [
          Icon(
            camera['role'] == 'people'
                ? Icons.person_outline_rounded
                : Icons.directions_car_outlined,
            color: emerald,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  camera['name'] as String? ?? 'Kamera',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                Text(
                  '$role · ${camera['location'] ?? 'Lokasi belum diisi'}',
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
                Text(
                  camera['lastUpdate'] == null
                      ? 'Belum ada update'
                      : 'Update ${_cameraAlertTime(camera['lastUpdate'])}',
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '${camera['todayCount'] ?? 0}',
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 18,
                ),
              ),
              Text(
                stale
                    ? 'Terlambat'
                    : inactive
                    ? 'Di luar jam'
                    : 'Aktif',
                style: TextStyle(
                  color: color,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CameraDraft {
  _CameraDraft(Json value)
    : source = TextEditingController(text: value['source']?.toString() ?? ''),
      name = TextEditingController(text: value['name']?.toString() ?? ''),
      location = TextEditingController(
        text: value['location']?.toString() ?? '',
      ),
      role = value['role'] == 'vehicles' ? 'vehicles' : 'people',
      activeFrom = value['activeFrom'] as int? ?? 6,
      activeUntil = value['activeUntil'] as int? ?? 22;
  final TextEditingController source, name, location;
  String role;
  int activeFrom, activeUntil;
  Json toJson() => {
    'source': source.text.trim(),
    'name': name.text.trim(),
    'location': location.text.trim(),
    'role': role,
    'activeFrom': activeFrom,
    'activeUntil': activeUntil,
  };
  void dispose() {
    source.dispose();
    name.dispose();
    location.dispose();
  }
}

class _CameraConfigDialog extends StatefulWidget {
  const _CameraConfigDialog(this.api);
  final Api api;
  @override
  State<_CameraConfigDialog> createState() => _CameraConfigDialogState();
}

class _CameraConfigDialogState extends State<_CameraConfigDialog> {
  final List<_CameraDraft> drafts = [];
  bool loading = true, busy = false;
  String? error;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final rows = await widget.api.cameraSources();
      if (!mounted) return;
      setState(() {
        drafts.addAll(rows.map(_CameraDraft.new));
        loading = false;
      });
    } on Failure catch (e) {
      if (mounted) {
        setState(() {
          loading = false;
          error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          loading = false;
          error = 'Pengaturan kamera gagal dimuat.';
        });
      }
    }
  }

  @override
  void dispose() {
    for (final draft in drafts) {
      draft.dispose();
    }
    super.dispose();
  }

  Future<void> save() async {
    if (busy ||
        drafts.any(
          (d) =>
              d.source.text.trim().isEmpty ||
              d.name.text.trim().isEmpty ||
              d.location.text.trim().isEmpty,
        )) {
      setState(() => error = 'Lengkapi identitas, nama, dan lokasi.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.api.saveCameraSources(
        drafts.map((d) => d.toJson()).toList(),
      );
      if (mounted) Navigator.pop(context, true);
    } on Failure catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          error = 'Pengaturan kamera gagal disimpan.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Sumber kamera'),
    content: SizedBox(
      width: 520,
      child: loading
          ? const SizedBox(
              height: 80,
              child: Center(child: CircularProgressIndicator()),
            )
          : SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Identitas harus sama dengan sumber event yang tampil di aktivitas terbaru.',
                    style: TextStyle(color: muted, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  if (drafts.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(10),
                      child: Text(
                        'Belum ada kamera.',
                        style: TextStyle(color: muted),
                      ),
                    ),
                  for (var i = 0; i < drafts.length; i++) ...[
                    if (i > 0) const Divider(height: 22),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Kamera ${i + 1}',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                        IconButton(
                          onPressed: busy
                              ? null
                              : () {
                                  setState(() {
                                    drafts.removeAt(i).dispose();
                                  });
                                },
                          tooltip: 'Hapus',
                          icon: const Icon(Icons.delete_outline_rounded),
                        ),
                      ],
                    ),
                    TextField(
                      controller: drafts[i].source,
                      decoration: const InputDecoration(
                        labelText: 'Identitas sumber',
                        hintText: 'Nama perangkat atau IP',
                      ),
                    ),
                    TextField(
                      controller: drafts[i].name,
                      decoration: const InputDecoration(
                        labelText: 'Nama kamera',
                      ),
                    ),
                    TextField(
                      controller: drafts[i].location,
                      decoration: const InputDecoration(labelText: 'Lokasi'),
                    ),
                    DropdownButtonFormField<String>(
                      initialValue: drafts[i].role,
                      decoration: const InputDecoration(
                        labelText: 'Peran deteksi',
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'people',
                          child: Text('Manusia'),
                        ),
                        DropdownMenuItem(
                          value: 'vehicles',
                          child: Text('Kendaraan'),
                        ),
                      ],
                      onChanged: busy
                          ? null
                          : (next) {
                              if (next != null) {
                                setState(() => drafts[i].role = next);
                              }
                            },
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: drafts[i].activeFrom,
                            decoration: const InputDecoration(
                              labelText: 'Mulai pantau',
                            ),
                            items: [
                              for (var hour = 0; hour < 24; hour++)
                                DropdownMenuItem(
                                  value: hour,
                                  child: Text(
                                    '${hour.toString().padLeft(2, '0')}:00',
                                  ),
                                ),
                            ],
                            onChanged: busy
                                ? null
                                : (next) {
                                    if (next != null) {
                                      setState(
                                        () => drafts[i].activeFrom = next,
                                      );
                                    }
                                  },
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: drafts[i].activeUntil,
                            decoration: const InputDecoration(
                              labelText: 'Selesai pantau',
                            ),
                            items: [
                              for (var hour = 1; hour <= 24; hour++)
                                DropdownMenuItem(
                                  value: hour,
                                  child: Text(
                                    '${hour.toString().padLeft(2, '0')}:00',
                                  ),
                                ),
                            ],
                            onChanged: busy
                                ? null
                                : (next) {
                                    if (next != null) {
                                      setState(
                                        () => drafts[i].activeUntil = next,
                                      );
                                    }
                                  },
                          ),
                        ),
                      ],
                    ),
                  ],
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: busy || drafts.length >= 16
                          ? null
                          : () => setState(
                              () => drafts.add(_CameraDraft(const {})),
                            ),
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('Tambah kamera'),
                    ),
                  ),
                  if (error != null)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        error!,
                        style: const TextStyle(
                          color: Color(0xffb3261e),
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context, false),
        child: const Text('Batal'),
      ),
      FilledButton(
        onPressed: loading || busy ? null : save,
        child: busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Simpan'),
      ),
    ],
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
          icon: Icons.manage_search_rounded,
          title: 'Audit',
          subtitle: 'Aktivitas',
          onTap: () => open(AuditPage(api)),
        ),
        _OwnerMenuEntry(
          icon: Icons.person_outline_rounded,
          title: 'Profil',
          subtitle: 'Akun saya',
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

class OwnerNotificationsButton extends StatefulWidget {
  const OwnerNotificationsButton({super.key, required this.api});
  final Api api;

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
      if (mounted && jsonEncode(next) != jsonEncode(alerts)) {
        setState(() => alerts = next);
      }
    } on Failure {
      // Keep the last notification count while the local server reconnects.
    }
  }

  Future<void> openNotifications() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            OwnerNotificationsPage(api: widget.api, initialAlerts: alerts),
      ),
    );
    if (!mounted) return;
    refresh();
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

  String _title(Json alert) {
    if (alert['alertType'] == 'schedule_overdue') {
      return 'Shift melewati jadwal';
    }
    if (alert['closingVariance'] is int) return 'Selisih tutup shift';
    return 'Selisih buka shift';
  }

  String _details(Json alert) {
    if (alert['alertType'] == 'schedule_overdue') {
      final end = alert['scheduledEndAt'] as String?;
      return 'Jadwal ${alert['scheduleName'] ?? 'shift'} selesai${end == null ? '' : ' ${timeWib(end)}'}';
    }
    final variance =
        ((alert['closingVariance'] ?? alert['openingVariance']) as int? ?? 0)
            .abs();
    return 'Selisih ${rupiah(variance)}';
  }

  @override
  Widget build(BuildContext context) {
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
                              color: Colors.white,
                              outline: true,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Icon(
                                    Icons.info_outline_rounded,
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
                                        if (alert['closedAt'] is String ||
                                            alert['openedAt'] is String) ...[
                                          const SizedBox(height: 3),
                                          Text(
                                            timeWib(
                                              (alert['closedAt'] ??
                                                      alert['openedAt'])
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
                      ],
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
