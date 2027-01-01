import 'dart:convert';
import 'dart:typed_data';

import 'package:file_saver/file_saver.dart';
import 'package:flutter/material.dart';

import 'api.dart';
import 'design.dart';
import 'sales.dart';

Widget queryBody<T>({
  required Future<T> future,
  required Widget Function(T) data,
  required VoidCallback retry,
}) => FutureBuilder<T>(
  future: future,
  builder: (context, snapshot) {
    if (snapshot.connectionState == ConnectionState.waiting) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: LinearProgressIndicator(),
      );
    }
    if (snapshot.hasError) {
      final error = snapshot.error;
      return Column(
        children: [
          Notice(
            'Data tidak tersedia',
            error is Failure
                ? error.message
                : 'Coba muat ulang data dari server lokal.',
            kind: 'error',
          ),
          const SizedBox(height: 10),
          ActionButton('Muat ulang', retry, secondary: true),
        ],
      );
    }
    return data(snapshot.data as T);
  },
);

Color statusColor(Ticket row) => row.usedAt != null
    ? muted
    : row.paid
    ? emerald
    : row.paymentStatus == 'failed' || row.paymentStatus == 'cancelled'
    ? red
    : amber;

String wibDayKey(DateTime utc) {
  final wib = utc.toUtc().add(const Duration(hours: 7));
  return '${wib.year}-${wib.month}-${wib.day}';
}

int wibDaysAgo(String value) {
  final stamp = DateTime.parse(value).toUtc().add(const Duration(hours: 7));
  final now = DateTime.now().toUtc().add(const Duration(hours: 7));
  final today = DateTime.utc(now.year, now.month, now.day);
  final day = DateTime.utc(stamp.year, stamp.month, stamp.day);
  return today.difference(day).inDays;
}

class SaleFilters {
  const SaleFilters({
    this.period = 'Semua',
    this.type = 'Semua',
    this.method = 'Semua',
    this.payment = 'Semua',
    this.ticket = 'Semua',
    this.shiftId = 'Semua',
  });
  final String period;
  final String type;
  final String method;
  final String payment;
  final String ticket;
  final String shiftId;

  int get active => [
    period,
    type,
    method,
    payment,
    ticket,
    shiftId,
  ].where((v) => v != 'Semua').length;
  bool get any => active > 0;

  String get summary => [
    if (period != 'Semua') period,
    if (type != 'Semua') type,
    if (method != 'Semua') method,
    if (payment != 'Semua') payment,
    if (ticket != 'Semua') 'Tiket $ticket',
    if (shiftId != 'Semua') shiftId,
  ].join(' · ');

  bool matches(Ticket row) {
    if (shiftId != 'Semua' && row.data['shiftId'] != shiftId) return false;
    if (payment == 'Lunas' && row.paymentStatus != 'paid') return false;
    if (payment == 'Menunggu' && row.paymentStatus != 'pending') {
      return false;
    }
    if (payment == 'Gagal' && row.paymentStatus != 'failed') return false;
    if (payment == 'Dibatalkan' && row.paymentStatus != 'cancelled') {
      return false;
    }
    if (type == 'Tiket' && row.category != null) return false;
    if (type == 'Parkir' && row.category == null) return false;
    if (method != 'Semua' && row.methodLabel != method) return false;
    if (ticket == 'Belum' && (row.category != null || row.usedAt != null)) {
      return false;
    }
    if (ticket == 'Terpakai' && (row.category != null || row.usedAt == null)) {
      return false;
    }
    if (period != 'Semua') {
      final days = wibDaysAgo('${row.data['paidAt'] ?? row.createdAt}');
      if (days < 0) return false;
      if (period == 'Hari ini' && days != 0) return false;
      if (period == '7 hari' && days > 6) return false;
      if (period == '30 hari' && days > 29) return false;
    }
    return true;
  }
}

class HistoryPage extends StatefulWidget {
  const HistoryPage(
    this.api, {
    super.key,
    this.activeKey = 0,
    this.rows,
    this.reportPeriod,
  });
  final Api api;
  final int activeKey;
  final List<Ticket>? rows;
  final String? reportPeriod;
  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  late Future<List<Ticket>> rows = load();
  late Future<Json> shiftStatus = widget.api.currentShift();
  Future<List<Json>>? scans;
  String search = '';
  SaleFilters filters = const SaleFilters();
  int show = 20;
  String scanQuery = '';
  String scanPeriod = 'Semua';

  bool get _canScan => widget.api.session?.role == Role.validasi;

  @override
  void initState() {
    super.initState();
    if (_canScan) scans = widget.api.scans();
  }

  Future<List<Ticket>> load() async {
    if (widget.api.session?.role == Role.loket) {
      final status = await widget.api.currentShift();
      final shift = status['shift'] as Json?;
      if (shift == null || shift['status'] != 'open') {
        throw const Failure(
          'shift_required',
          'Buka shift untuk melihat riwayat transaksi loket.',
        );
      }
    }
    if (widget.rows != null) {
      final snapshot = widget.rows!;
      if (widget.api.session?.role != Role.owner || snapshot.isEmpty) {
        return snapshot;
      }
      // Refresh report rows so status changes made in the detail view are
      // reflected when returning to the filtered list.
      final numbers = snapshot.map((row) => row.number).toSet();
      final fresh = await widget.api.history();
      return fresh.where((row) => numbers.contains(row.number)).toList();
    }
    return widget.api.history();
  }

  @override
  void didUpdateWidget(covariant HistoryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.activeKey != oldWidget.activeKey ||
        widget.rows != oldWidget.rows) {
      rows = load();
      if (widget.api.session?.role == Role.loket) {
        shiftStatus = widget.api.currentShift();
      }
      if (_canScan) scans = widget.api.scans();
    }
  }

  Future<void> details(Ticket ticket) async {
    final role = widget.api.session!.role;
    if (role == Role.loket) {
      try {
        final receipt = await widget.api.receipt(ticket.number);
        if (mounted) {
          await Navigator.push<void>(
            context,
            MaterialPageRoute(builder: (_) => ReceiptPage(widget.api, receipt)),
          );
        }
        if (mounted) {
          setState(() {
            rows = load();
          });
        }
      } on Failure catch (failure) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(failure.message)));
        }
      }
    } else {
      final changed = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => TransactionDetail(widget.api, ticket),
        ),
      );
      if (changed == true && mounted) {
        setState(() {
          rows = load();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final role = widget.api.session!.role;
    if (role == Role.validasi) return _scanHistory();
    if (role == Role.loket) {
      return FutureBuilder<Json>(
        future: shiftStatus,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const PageBody(
              title: 'Riwayat loket',
              subtitle: 'Memeriksa shift',
              children: [LinearProgressIndicator()],
            );
          }
          if (snapshot.hasError) {
            final failure = snapshot.error;
            final missing = failure is Failure && failure.code == 'not_found';
            return PageBody(
              title: 'Riwayat loket',
              subtitle: widget.api.session?.station ?? 'Loket',
              children: [
                Notice(
                  missing ? 'Server perlu dimulai ulang' : 'Riwayat belum siap',
                  missing
                      ? 'Mulai ulang server lokal agar fitur shift tersedia.'
                      : 'Periksa koneksi server lalu coba lagi.',
                  kind: 'warning',
                ),
                ActionButton(
                  'Coba lagi',
                  () => setState(() {
                    shiftStatus = widget.api.currentShift();
                  }),
                  secondary: true,
                ),
              ],
            );
          }
          final shift = snapshot.data?['shift'] as Json?;
          if (shift == null || shift['status'] != 'open') {
            return PageBody(
              title: 'Riwayat loket',
              subtitle: widget.api.session?.station ?? 'Loket',
              children: const [
                Notice(
                  'Shift belum dibuka',
                  'Buka shift untuk melihat riwayat transaksi loket.',
                  kind: 'warning',
                ),
              ],
            );
          }
          return _ticketHistory(role);
        },
      );
    }
    return _ticketHistory(role);
  }

  Widget _ticketHistory(Role role) => PageBody(
    title: widget.rows != null
        ? 'Rincian laporan'
        : role == Role.owner
        ? 'Transaksi'
        : 'Riwayat loket',
    subtitle:
        widget.reportPeriod ??
        (role == Role.owner
            ? 'Tiket masuk dan parkir'
            : '${widget.api.session?.station ?? role.station} · Akun Anda'),
    onBack: widget.rows != null ? () => Navigator.pop(context) : null,
    showHeader: widget.rows != null,
    pinnedTop: Material(
      color: canvas,
      elevation: 1,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    textInputAction: TextInputAction.search,
                    decoration: const InputDecoration(
                      hintText: 'Cari transaksi',
                      prefixIcon: Icon(Icons.search_rounded),
                    ),
                    onChanged: (value) => setState(() {
                      search = value.trim().toUpperCase();
                      show = 20;
                    }),
                  ),
                ),
                const SizedBox(width: 10),
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    SizedBox.square(
                      dimension: 52,
                      child: IconButton.filledTonal(
                        tooltip: filters.any
                            ? filters.summary
                            : 'Filter transaksi',
                        onPressed: filter,
                        icon: const Icon(Icons.tune_rounded),
                      ),
                    ),
                    if (filters.any)
                      Positioned(
                        right: 2,
                        top: 2,
                        child: Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: emerald,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    ),
    children: [
      queryBody(
        future: rows,
        retry: () => setState(() {
          rows = load();
        }),
        data: (data) {
          final match = data
              .where(
                (row) =>
                    (row.number.contains(search) ||
                        (row.data['cartId'] as String? ?? '')
                            .toUpperCase()
                            .contains(search)) &&
                    filters.matches(row),
              )
              .toList();
          final visibleOrders = match
              .map((row) => row.data['cartId'] as String? ?? row.number)
              .toSet()
              .length;
          if (match.isEmpty) {
            return Notice(
              'Tidak ada transaksi',
              data.isEmpty ? 'Belum ada data.' : 'Ubah filter.',
              kind: 'plain',
            );
          }
          return Column(
            children: [
              Panel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Daftar transaksi',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        Text(
                          role == Role.owner
                              ? '$visibleOrders order'
                              : '${match.length} transaksi',
                          style: const TextStyle(
                            color: muted,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (role == Role.owner) ...[
                          const SizedBox(width: 6),
                          IconButton.filledTonal(
                            tooltip: 'Ekspor CSV',
                            onPressed: match.isEmpty
                                ? null
                                : () => exportTransactions(match),
                            icon: const Icon(Icons.download_rounded, size: 19),
                          ),
                        ],
                      ],
                    ),
                    const Divider(height: 20),
                    for (final entry in match.take(show).indexed) ...[
                      if (entry.$1 > 0) const Divider(height: 1),
                      _TransactionListTile(
                        row: entry.$2,
                        onTap: () => details(entry.$2),
                      ),
                    ],
                  ],
                ),
              ),
              if (match.length > show) ...[
                const SizedBox(height: 12),
                ActionButton(
                  'Lainnya',
                  () => setState(() => show += 20),
                  secondary: true,
                ),
              ],
            ],
          );
        },
      ),
    ],
  );

  Widget _scanHistory() {
    return PageBody(
      title: 'Riwayat scan',
      subtitle:
          '${widget.api.session?.station ?? 'Pintu Utama'} · Pemindaian saya',
      children: [
        TextField(
          decoration: const InputDecoration(
            labelText: 'Cari nomor tiket',
            hintText: 'Contoh: TRX-000082',
            prefixIcon: Icon(Icons.search),
          ),
          onChanged: (value) =>
              setState(() => scanQuery = value.trim().toUpperCase()),
        ),
        Wrap(
          spacing: 8,
          children: [
            for (final period in const ['Semua', 'Hari ini', '7 hari'])
              ChoiceChip(
                label: Text(period),
                selected: scanPeriod == period,
                onSelected: (_) => setState(() => scanPeriod = period),
              ),
          ],
        ),
        queryBody(
          future: scans ?? (scans = widget.api.scans()),
          retry: () => setState(() {
            scans = widget.api.scans();
          }),
          data: (data) {
            final match = data.where((row) {
              final number = (row['number'] as String?)?.toUpperCase() ?? '';
              if (scanQuery.isNotEmpty && !number.contains(scanQuery)) {
                return false;
              }
              if (scanPeriod != 'Semua') {
                final days = wibDaysAgo(row['at'] as String);
                if (days < 0) return false;
                if (scanPeriod == 'Hari ini' && days != 0) return false;
                if (scanPeriod == '7 hari' && days > 6) return false;
              }
              return true;
            }).toList();
            if (match.isEmpty) {
              return const Notice(
                'Belum ada pemindaian',
                'Belum ada pemindaian.',
                kind: 'plain',
              );
            }
            return Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${match.length} hasil',
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final row in match.take(100)) scanTile(row),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget scanTile(Json row) {
    final rejected = row['result'] == 'rejected';
    final station = row['station'] as String?;
    final action = row['action'] == 'admit' ? 'Validasi' : 'Pemeriksaan';
    final people = row['people'];
    final status = rejected
        ? 'Ditolak'
        : row['result'] == 'admitted'
        ? 'Berhasil'
        : 'Sah';
    final detail = [
      action,
      if (station != null) station,
      if (!rejected && people != null) '$people orang',
      if (rejected) rejectLabel(row['code'] as String?),
    ].join(' · ');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        (row['number'] as String?) ?? 'Token tidak dikenali',
        style: const TextStyle(fontWeight: FontWeight.w700),
      ),
      subtitle: Text('${timeWib(row['at'] as String)}\n$detail'),
      isThreeLine: true,
      trailing: Text(
        status,
        style: TextStyle(
          color: rejected ? red : emerald,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  String rejectLabel(String? code) => switch (code) {
    'invalid_ticket' => 'QR tidak sah atau belum lunas',
    'already_used' => 'Sudah digunakan',
    'group_incomplete' => 'Rombongan belum lengkap',
    _ => 'Ditolak server',
  };

  Future<void> filter() async {
    final allRows = await rows;
    if (!mounted) return;
    final shifts =
        allRows
            .map((row) => row.data['shiftId'] as String?)
            .whereType<String>()
            .toSet()
            .toList()
          ..sort((a, b) => b.compareTo(a));
    final result = await showModalBottomSheet<SaleFilters>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SaleFilter(filters, shifts: shifts),
    );
    if (result != null && mounted) {
      setState(() {
        filters = result;
        show = 20;
      });
    }
  }

  Future<void> exportTransactions(List<Ticket> selected) async {
    String cell(Object? value) {
      var text = '${value ?? ''}';
      if (RegExp(r'^\s*[=+@\-]').hasMatch(text)) text = "'$text";
      return '"${text.replaceAll('"', '""')}"';
    }

    final rows = <List<Object?>>[
      [
        'nomor',
        'jenis',
        'kategori',
        'jumlah',
        'satuan',
        'nominal_rp',
        'metode',
        'status_pembayaran',
        'status_tiket',
        'waktu_wib',
        'loket',
        'petugas',
        'order',
        'shift',
      ],
      for (final row in selected)
        [
          row.number,
          row.category == null ? 'tiket masuk' : 'parkir',
          row.category ?? '',
          row.quantity,
          row.unit,
          row.total,
          row.methodLabel,
          row.paymentLabel,
          row.status,
          timeWib((row.data['paidAt'] ?? row.createdAt) as String),
          row.station ?? '',
          row.cashier,
          row.data['cartId'] ?? row.number,
          row.data['shiftId'] ?? '',
        ],
    ];
    final csv = rows.map((row) => row.map(cell).join(',')).join('\r\n');
    final now = DateTime.now();
    final name =
        'transaksi-${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    try {
      final path = await FileSaver.instance.saveFile(
        name: name,
        fileExtension: 'csv',
        mimeType: MimeType.csv,
        bytes: Uint8List.fromList(utf8.encode('\uFEFF$csv\r\n')),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            path.isEmpty ? 'CSV berhasil disiapkan.' : 'CSV disimpan.',
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('CSV tidak dapat disimpan.')),
      );
    }
  }
}

class _TransactionListTile extends StatelessWidget {
  const _TransactionListTile({required this.row, required this.onTap});
  final Ticket row;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isAdmission = row.category == null;
    final shiftId = row.data['shiftId'] as String?;
    final color = statusColor(row);
    final background = row.paid
        ? const Color(0xffe8f5ff)
        : row.paymentStatus == 'failed' || row.paymentStatus == 'cancelled'
        ? rose
        : cream;
    final categoryIcon = isAdmission
        ? Icons.confirmation_number_outlined
        : (row.category ?? '').toLowerCase().contains('motor')
        ? Icons.two_wheeler
        : Icons.directions_car_outlined;
    final source = [
      if (shiftId != null) 'Shift ${shiftId.replaceFirst('SHIFT-', 'S')}',
      if (row.station != null) row.station!,
      row.cashier,
    ].join(' · ');
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: isAdmission
                      ? const Color(0xffe8f4ff)
                      : const Color(0xffedf6fc),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(categoryIcon, color: forest, size: 19),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${isAdmission ? 'Tiket masuk' : 'Parkir · ${row.category}'} · ${row.quantity} ${row.unit}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: ink,
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          rupiah(row.total),
                          maxLines: 1,
                          style: const TextStyle(
                            color: ink,
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${row.number} · ${timeWib((row.data['paidAt'] ?? row.createdAt) as String)} · ${row.methodLabel}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: muted, fontSize: 11),
                    ),
                    if (source.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        source,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: muted, fontSize: 10),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 7),
              Container(
                constraints: const BoxConstraints(maxWidth: 86),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  row.status,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SaleFilter extends StatefulWidget {
  const SaleFilter(this.initial, {super.key, this.shifts = const []});
  final SaleFilters initial;
  final List<String> shifts;
  @override
  State<SaleFilter> createState() => _SaleFilterState();
}

class _SaleFilterState extends State<SaleFilter> {
  late String period = widget.initial.period;
  late String type = widget.initial.type;
  late String method = widget.initial.method;
  late String payment = widget.initial.payment;
  late String ticket = widget.initial.ticket;
  late String shiftId = widget.initial.shiftId;

  @override
  Widget build(BuildContext context) => SafeArea(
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
                  'Filter transaksi',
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
          const SizedBox(height: 10),
          _choice('Periode', period, const [
            'Semua',
            'Hari ini',
            '7 hari',
            '30 hari',
          ], (value) => setState(() => period = value)),
          _choice('Jenis', type, const [
            'Semua',
            'Tiket',
            'Parkir',
          ], (value) => setState(() => type = value)),
          _choice('Metode', method, const [
            'Semua',
            'Tunai',
            'QRIS',
            'Transfer',
          ], (value) => setState(() => method = value)),
          _choice('Bayar', payment, const [
            'Semua',
            'Lunas',
            'Menunggu',
            'Gagal',
            'Dibatalkan',
          ], (value) => setState(() => payment = value)),
          _choice('Tiket', ticket, const [
            'Semua',
            'Belum',
            'Terpakai',
          ], (value) => setState(() => ticket = value)),
          if (widget.shifts.isNotEmpty)
            _choice('Shift', shiftId, [
              'Semua',
              ...widget.shifts,
            ], (value) => setState(() => shiftId = value)),
          const SizedBox(height: 8),
          ActionButton(
            'Terapkan',
            () => Navigator.pop(
              context,
              SaleFilters(
                period: period,
                type: type,
                method: method,
                payment: payment,
                ticket: ticket,
                shiftId: shiftId,
              ),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, const SaleFilters()),
            child: const Text('Reset'),
          ),
        ],
      ),
    ),
  );

  Widget _choice(
    String label,
    String value,
    List<String> options,
    ValueChanged<String> onChanged,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final option in options)
          DropdownMenuItem(value: option, child: Text(option)),
      ],
      onChanged: (next) {
        if (next != null) onChanged(next);
      },
    ),
  );
}

class TransactionDetail extends StatefulWidget {
  const TransactionDetail(this.api, this.ticket, {super.key});
  final Api api;
  final Ticket ticket;
  @override
  State<TransactionDetail> createState() => _TransactionDetailState();
}

class _TransactionDetailState extends State<TransactionDetail> {
  late Ticket ticket = widget.ticket;
  final evidence = TextEditingController();
  List<Json> corrections = [];
  Future<Json?>? proofFuture;
  bool busy = false;
  bool changed = false;
  String? error;
  bool get isOwner => widget.api.session?.role == Role.owner;

  @override
  void initState() {
    super.initState();
    if (isOwner) {
      _loadCorrections();
      proofFuture = widget.api.paymentProof(ticket.number);
    }
  }

  Future<void> _loadCorrections() async {
    try {
      final rows = await widget.api.corrections();
      if (mounted) {
        setState(
          () => corrections = rows
              .where((row) => row['number'] == ticket.number)
              .toList(),
        );
      }
    } on Failure {
      // Detail transaksi tetap dapat dibaca saat daftar koreksi gagal dimuat.
    }
  }

  @override
  void dispose() {
    evidence.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pending = ticket.paymentStatus == 'pending';
    final history = ticket.paymentHistory.reversed.toList();
    final lastNote = history.isEmpty ? null : history.first['note'] as String?;
    return Scaffold(
      body: PageBody(
        title: 'Detail transaksi',
        subtitle: '${ticket.number} · ${timeWib(ticket.createdAt)}',
        onBack: busy ? null : () => Navigator.pop(context, changed),
        footer: isOwner && pending
            ? ActionButton(
                busy ? 'Menyimpan…' : 'Verifikasi',
                busy || evidence.text.trim().length < 8 ? null : verify,
              )
            : null,
        children: [
          Amount(
            ticket.paid
                ? 'Lunas'
                : pending
                ? 'Menunggu'
                : ticket.paymentLabel,
            rupiah(ticket.total),
            '${ticket.quantity} ${ticket.unit} × ${rupiah(ticket.unitPrice)} · ${ticket.methodLabel}',
          ),
          if (ticket.data['cartId'] is String)
            Notice(
              'Order ${(ticket.data['cartId'] as String).substring((ticket.data['cartId'] as String).length - 6)}',
              '${ticket.data['shiftId'] ?? 'Shift lama'} · ${ticket.station ?? 'Loket'} · ${ticket.cashier}',
              kind: 'plain',
            ),
          if (ticket.paid)
            Notice(
              'Lunas',
              ticket.token != null
                  ? 'QR terbit untuk ${ticket.quantity} orang.'
                  : 'Parkir · tanpa QR masuk.',
            )
          else if (pending)
            const Notice(
              'Menunggu',
              'Dana belum terkonfirmasi. Jangan berikan tiket QR.',
              kind: 'warning',
            )
          else
            Notice(
              ticket.paymentLabel,
              lastNote ?? 'QR tidak diterbitkan.',
              kind: 'error',
            ),
          if (ticket.usedAt != null)
            Notice(
              'Terpakai',
              'Validasi ${timeWib(ticket.usedAt!)}.',
              kind: 'plain',
            ),
          if (isOwner && proofFuture != null)
            FutureBuilder<Json?>(
              future: proofFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const LinearProgressIndicator();
                }
                final proof = snapshot.data;
                if (proof == null || proof['image'] is! String) {
                  return const SizedBox.shrink();
                }
                return Panel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Foto bukti pembayaran',
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      if (proof['at'] is String)
                        Text(
                          '${timeWib(proof['at'] as String)} · ${proof['by'] ?? 'Loket'}',
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox(
                          height: 360,
                          width: double.infinity,
                          child: Image.memory(
                            base64Decode(proof['image'] as String),
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ticket.category ?? 'Tiket masuk',
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                Text(
                  '${ticket.quantity} ${ticket.unit} × ${rupiah(ticket.unitPrice)}',
                ),
                if (ticket.reference != null)
                  Text('Referensi: ${ticket.reference}'),
                if (ticket.data['transferAccount'] is Json)
                  Text(
                    'Tujuan: ${(ticket.data['transferAccount'] as Json)['bank']} · ${(ticket.data['transferAccount'] as Json)['number']} · ${(ticket.data['transferAccount'] as Json)['name']}',
                  ),
                if (ticket.station != null) Text('Loket: ${ticket.station}'),
                Text('Petugas: ${ticket.cashier}'),
                if (ticket.usedAt != null)
                  Text('Validasi: ${timeWib(ticket.usedAt!)}'),
                if (ticket.data['validator'] is String)
                  Text('Petugas validasi: ${ticket.data['validator']}'),
                if (ticket.data['paidAt'] is String)
                  Text(
                    'Pembayaran: ${timeWib(ticket.data['paidAt'] as String)}',
                  ),
                if (ticket.data['verifiedBy'] is String)
                  Text('Diverifikasi: ${ticket.data['verifiedBy']}'),
                if (ticket.printCount > 0)
                  Text('Struk dicetak/diunduh: ${ticket.printCount} kali'),
              ],
            ),
          ),
          if (isOwner && pending) ...[
            const Notice(
              'Cek pembayaran',
              'Cocokkan nominal dan referensi.',
              kind: 'warning',
            ),
            TextField(
              controller: evidence,
              enabled: !busy,
              maxLength: 300,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: 'Catatan verifikasi',
              ),
              onChanged: (_) => setState(() {}),
            ),
            ActionButton(
              'Tandai gagal',
              busy ? null : () => markPayment('failed'),
              secondary: true,
            ),
            const SizedBox(height: 8),
            ActionButton(
              'Batalkan pembayaran',
              busy ? null : () => markPayment('cancelled'),
              secondary: true,
            ),
          ],
          if (history.isNotEmpty)
            Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  title('Riwayat pembayaran'),
                  for (final entry in history)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            actionLabel(entry['action'] as String?),
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          Text(
                            '${timeWib(entry['at'] as String)} · ${entry['by']}',
                            style: const TextStyle(color: muted, fontSize: 13),
                          ),
                          if ((entry['note'] as String?)?.isNotEmpty == true)
                            Text('${entry['note']}'),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (isOwner)
            Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  title('Permintaan koreksi'),
                  if (corrections.isEmpty)
                    const Text(
                      'Belum ada permintaan koreksi untuk transaksi ini. Permintaan dicatat sebagai pengawasan; transaksi dan QR tidak berubah.',
                      style: TextStyle(color: muted),
                    ),
                  for (final row in corrections)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${row['id']} · ${row['status']}',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          Text('${row['reason']}'),
                          Text(
                            '${timeWib(row['at'] as String)} · ${row['requestedBy']}',
                            style: const TextStyle(color: muted, fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                  if (ticket.paid) ...[
                    const SizedBox(height: 8),
                    ActionButton(
                      'Catat permintaan koreksi',
                      busy ? null : requestCorrection,
                      secondary: true,
                    ),
                  ],
                ],
              ),
            ),
          if (error != null)
            Notice('Tindakan belum dikonfirmasi', error!, kind: 'warning'),
          if (busy) const LinearProgressIndicator(),
        ],
      ),
    );
  }

  String actionLabel(String? action) => switch (action) {
    'paid' => 'Pembayaran lunas',
    'failed' => 'Pembayaran ditandai gagal',
    'cancelled' => 'Pembayaran dibatalkan',
    _ => 'Dicatat menunggu verifikasi',
  };

  Future<void> verify() async {
    final confirmation = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Konfirmasi verifikasi'),
        content: Text(
          '${ticket.number} · ${rupiah(ticket.total)}\n\nPastikan dana sudah diterima pada kanal resmi.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Simpan sebagai lunas'),
          ),
        ],
      ),
    );
    if (!mounted || confirmation != true || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.api.verify(
        ticket.number,
        evidence.text.trim(),
      );
      if (mounted) {
        setState(() {
          ticket = result;
          changed = true;
          evidence.clear();
        });
      }
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> markPayment(String action) async {
    final failed = action == 'failed';
    final reason = await showDialog<String>(
      context: context,
      builder: (_) => ReasonDialog(
        title: failed ? 'Tandai pembayaran gagal?' : 'Batalkan pembayaran?',
        label: 'Alasan dan bukti pemeriksaan',
        confirmLabel: failed ? 'Tandai gagal' : 'Batalkan pembayaran',
      ),
    );
    if (!mounted || reason == null || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.api.markPayment(
        ticket.number,
        action,
        reason,
      );
      if (mounted) {
        setState(() {
          ticket = result;
          changed = true;
          evidence.clear();
        });
      }
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> requestCorrection() async {
    final reason = await showDialog<String>(
      context: context,
      builder: (_) => const ReasonDialog(
        title: 'Catat permintaan koreksi',
        label: 'Alasan permintaan koreksi atau pembatalan',
        confirmLabel: 'Catat permintaan',
      ),
    );
    if (!mounted || reason == null || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final record = await widget.api.correction(ticket.number, reason);
      if (mounted) {
        setState(() {
          corrections = [record, ...corrections];
          changed = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Permintaan koreksi dicatat. Transaksi belum diubah.',
            ),
          ),
        );
      }
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class ReasonDialog extends StatefulWidget {
  const ReasonDialog({
    super.key,
    required this.title,
    required this.label,
    required this.confirmLabel,
    this.minLength = 8,
  });
  final String title;
  final String label;
  final String confirmLabel;
  final int minLength;
  @override
  State<ReasonDialog> createState() => _ReasonDialogState();
}

class _ReasonDialogState extends State<ReasonDialog> {
  final reason = TextEditingController();
  String? error;

  @override
  void dispose() {
    reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: reason,
          autofocus: true,
          maxLength: 300,
          minLines: 2,
          maxLines: 4,
          decoration: InputDecoration(labelText: widget.label),
          onChanged: (_) {
            if (error != null) setState(() => error = null);
          },
        ),
        if (error != null)
          Align(
            alignment: Alignment.centerLeft,
            child: Text(error!, style: const TextStyle(color: red)),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Batal'),
      ),
      FilledButton(
        onPressed: () {
          final value = reason.text.trim();
          if (value.length < widget.minLength) {
            setState(
              () => error =
                  'Tuliskan minimal ${widget.minLength} karakter agar dapat ditelusuri.',
            );
            return;
          }
          Navigator.pop(context, value);
        },
        child: Text(widget.confirmLabel),
      ),
    ],
  );
}

class ShiftOpenDialog extends StatefulWidget {
  const ShiftOpenDialog({super.key});

  @override
  State<ShiftOpenDialog> createState() => _ShiftOpenDialogState();
}

class _ShiftOpenDialogState extends State<ShiftOpenDialog> {
  final cash = TextEditingController(text: '200.000');

  @override
  void dispose() {
    cash.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final amount = parseNominal(cash.text);
    return AlertDialog(
      title: const Text('Buka shift'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Hitung uang di laci sebelum mulai transaksi.'),
          const SizedBox(height: 10),
          TextField(
            controller: cash,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: const [ThousandsSeparatorInputFormatter()],
            decoration: const InputDecoration(
              labelText: 'Kas awal',
              prefixText: 'Rp ',
            ),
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
          onPressed: amount == null
              ? null
              : () => Navigator.pop(context, amount),
          child: const Text('Buka shift'),
        ),
      ],
    );
  }
}

class AccountPage extends StatefulWidget {
  const AccountPage(this.api, this.onLogout, {super.key, this.back});
  final Api api;
  final VoidCallback onLogout;
  final VoidCallback? back;
  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  Json? shiftInfo;
  bool shiftLoading = false;
  bool shiftBusy = false;
  String? shiftError;

  Api get api => widget.api;

  @override
  void initState() {
    super.initState();
    if (api.session?.role == Role.loket) loadShift();
  }

  Future<void> loadShift() async {
    setState(() {
      shiftLoading = true;
      shiftError = null;
    });
    try {
      final info = await api.currentShift();
      if (mounted) setState(() => shiftInfo = info);
    } on Failure catch (failure) {
      if (mounted) {
        setState(
          () => shiftError = failure.code == 'not_found'
              ? 'Server perlu dimulai ulang untuk memuat status shift.'
              : failure.message,
        );
      }
    } finally {
      if (mounted) setState(() => shiftLoading = false);
    }
  }

  Future<void> openShift() async {
    if (shiftBusy) return;
    final openingCash = await showDialog<int>(
      context: context,
      builder: (_) => const ShiftOpenDialog(),
    );
    if (openingCash == null || !mounted) return;
    setState(() {
      shiftBusy = true;
      shiftError = null;
    });
    try {
      final opened = await api.openShift(openingCash, requestId());
      if (!mounted) return;
      setState(() => shiftInfo = {'shift': opened});
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Shift dibuka.')));
    } on Failure catch (failure) {
      try {
        final latest = await api.currentShift();
        if (mounted) setState(() => shiftInfo = latest);
      } on Failure {
        if (mounted) setState(() => shiftError = failure.message);
      }
      if (mounted && shiftInfo?['shift'] == null) {
        setState(() => shiftError = failure.message);
      }
    } finally {
      if (mounted) setState(() => shiftBusy = false);
    }
  }

  Future<void> closeShift() async {
    final outboxKey = 'wisata.outbox.${api.base}.${api.session!.user}';
    final saleDraftKey = 'wisata.sale.${api.base}.${api.session!.user}';
    try {
      final preferences = SecureLocalStore();
      final values = await Future.wait([
        preferences.read(outboxKey),
        preferences.read(saleDraftKey),
      ]);
      final raw = values[0];
      final queued = raw == null ? 0 : (jsonDecode(raw) as List).length;
      if (queued > 0 || values[1] != null) {
        final count = queued + (values[1] != null ? 1 : 0);
        if (mounted) {
          setState(() {
            shiftError =
                '$count transaksi belum selesai. Sambungkan server dan selesaikan transaksi sebelum menutup shift.';
          });
        }
        return;
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => shiftError =
              'Antrean transaksi tidak dapat diperiksa. Coba lagi sebelum menutup shift.',
        );
      }
      return;
    }
    if (!mounted) return;
    final closingCash = await showDialog<int>(
      context: context,
      builder: (_) => const ShiftCloseDialog(),
    );
    if (closingCash == null || !mounted) return;
    setState(() {
      shiftBusy = true;
      shiftError = null;
    });
    try {
      final report = await api.closeShift(closingCash, requestId());
      if (mounted) setState(() => shiftInfo = {'shift': null});
      final printed = await printShiftSummary(report);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              printed
                  ? 'Shift ditutup. Ringkasan dicetak.'
                  : 'Shift ditutup. Ringkasan ada di laporan shift.',
            ),
          ),
        );
      }
      try {
        await api.logout();
      } on Failure catch (_) {}
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
        widget.onLogout();
      }
    } on Failure catch (failure) {
      try {
        final latest = await api.currentShift();
        if (latest['shift'] == null) {
          if (mounted) setState(() => shiftInfo = latest);
          return;
        }
      } on Failure {
        // Keep the original shift error for the user.
      }
      if (mounted) setState(() => shiftError = failure.message);
    } catch (_) {
      // The close is already committed before printer output is attempted.
      try {
        final latest = await api.currentShift();
        if (latest['shift'] == null && mounted) {
          setState(() => shiftInfo = latest);
        } else if (mounted) {
          setState(() => shiftError = 'Ringkasan shift belum tercetak.');
        }
      } on Failure {
        if (mounted) setState(() => shiftError = 'Periksa status shift.');
      }
    } finally {
      if (mounted) setState(() => shiftBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PageBody(
    title: 'Akun',
    subtitle: api.session!.role.label,
    onBack: widget.back,
    showHeader: widget.back != null,
    children: [
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              api.session!.display,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            Text(
              '${api.session!.user} · ${api.session!.station ?? api.session!.role.station}',
            ),
          ],
        ),
      ),
      if (api.session!.role == Role.loket) ...[
        if (shiftLoading) const LinearProgressIndicator(),
        if (shiftError != null) Notice('Shift', shiftError!, kind: 'warning'),
        if (!shiftLoading && shiftError == null)
          Panel(
            outline: true,
            child: Row(
              children: [
                const Icon(Icons.lock_clock_outlined, color: emerald),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        shiftInfo?['shift'] != null
                            ? 'Shift aktif'
                            : 'Shift tutup',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        shiftInfo?['shift'] != null
                            ? 'Shift ${shiftInfo?['shift']['scheduleName'] ?? shiftInfo?['shift']['id']} · ${shiftInfo?['shift']['id']}'
                            : 'Buka shift sebelum mulai menerima pembayaran.',
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                if (shiftInfo?['shift'] != null)
                  TextButton.icon(
                    onPressed: shiftBusy ? null : closeShift,
                    icon: shiftBusy
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.lock_outline_rounded),
                    label: const Text('Tutup'),
                  )
                else
                  TextButton.icon(
                    onPressed: shiftBusy ? null : openShift,
                    icon: shiftBusy
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.lock_open_rounded),
                    label: const Text('Buka'),
                  ),
              ],
            ),
          ),
        if (shiftError != null)
          ActionButton('Muat ulang shift', loadShift, secondary: true),
      ],
      ActionButton('Ubah kata sandi', () async {
        final changed = await Navigator.push<bool>(
          context,
          MaterialPageRoute(builder: (_) => PasswordPage(api)),
        );
        if (changed == true && context.mounted) {
          Navigator.of(context).popUntil((route) => route.isFirst);
          api.session = null;
          widget.onLogout();
        }
      }),
      ActionButton('Keluar', () async {
        try {
          await api.logout();
        } on Failure catch (_) {}
        if (context.mounted) {
          Navigator.of(context).popUntil((route) => route.isFirst);
          widget.onLogout();
        }
      }, secondary: true),
    ],
  );
}

class PasswordPage extends StatefulWidget {
  const PasswordPage(this.api, {super.key});
  final Api api;
  @override
  State<PasswordPage> createState() => _PasswordPageState();
}

class _PasswordPageState extends State<PasswordPage> {
  final current = TextEditingController(),
      next = TextEditingController(),
      repeat = TextEditingController();
  bool busy = false;
  String? error;
  @override
  void dispose() {
    current.dispose();
    next.dispose();
    repeat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'Ubah kata sandi',
      subtitle: 'Sesi berakhir setelah disimpan',
      onBack: busy ? null : () => Navigator.pop(context),
      footer: ActionButton(busy ? 'Menyimpan…' : 'Simpan', busy ? null : save),
      children: [
        for (final (controller, name) in [
          (current, 'Saat ini'),
          (next, 'Baru'),
          (repeat, 'Ulangi'),
        ])
          TextField(
            controller: controller,
            obscureText: true,
            enabled: !busy,
            decoration: InputDecoration(labelText: name),
          ),
        if (error != null)
          Notice('Tidak dapat menyimpan', error!, kind: 'error'),
      ],
    ),
  );
  Future<void> save() async {
    if (next.text.length < 14 || repeat.text != next.text) {
      setState(() => error = 'Minimal 14 karakter. Kata sandi harus cocok.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.api.changePassword(current.text, next.text);
      if (mounted) Navigator.pop(context, true);
    } on Failure catch (e) {
      if (mounted) setState(() => error = e.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}
