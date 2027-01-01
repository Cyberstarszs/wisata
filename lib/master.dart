import 'package:flutter/material.dart';

import 'api.dart';
import 'design.dart';
import 'operations.dart';

class MasterPage extends StatelessWidget {
  const MasterPage(this.api, {super.key, this.activeKey = 0});
  final Api api;
  final int activeKey;
  @override
  Widget build(BuildContext context) {
    void open(Widget page) =>
        Navigator.push<void>(context, MaterialPageRoute(builder: (_) => page));
    return PageBody(
      title: 'Data master',
      subtitle: 'Owner · Pengaturan operasional',
      showHeader: false,
      children: [
        _MasterEntry(
          icon: Icons.confirmation_number_outlined,
          title: 'Tiket',
          subtitle: 'Tarif masuk',
          onTap: () => open(SettingsPage(api, section: 'Tarif tiket masuk')),
        ),
        _MasterEntry(
          icon: Icons.directions_car_outlined,
          title: 'Parkir',
          subtitle: 'Kategori & tarif',
          onTap: () => open(SettingsPage(api, section: 'Tarif parkir')),
        ),
        _MasterEntry(
          icon: Icons.meeting_room_outlined,
          title: 'Loket',
          subtitle: 'Stasiun & pintu',
          onTap: () =>
              open(SettingsPage(api, section: 'Loket dan pintu masuk')),
        ),
        _MasterEntry(
          icon: Icons.settings_outlined,
          title: 'Operasional',
          subtitle: 'Lokasi, pembayaran & shift',
          onTap: () => open(SettingsPage(api)),
        ),
        _MasterEntry(
          icon: Icons.manage_accounts_outlined,
          title: 'Akun',
          subtitle: 'Pengguna & peran',
          onTap: () => open(UsersPage(api)),
        ),
      ],
    );
  }
}

class TransferAccountDialog extends StatefulWidget {
  const TransferAccountDialog({super.key, this.account});
  final Json? account;

  @override
  State<TransferAccountDialog> createState() => _TransferAccountDialogState();
}

class _TransferAccountDialogState extends State<TransferAccountDialog> {
  late final id = widget.account?['id'] as String? ?? requestId();
  late final bank = TextEditingController(
    text: widget.account?['bank'] as String? ?? '',
  );
  late final number = TextEditingController(
    text: widget.account?['number'] as String? ?? '',
  );
  late final name = TextEditingController(
    text: widget.account?['name'] as String? ?? '',
  );

  @override
  void dispose() {
    bank.dispose();
    number.dispose();
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final valid =
        bank.text.trim().isNotEmpty &&
        number.text.trim().isNotEmpty &&
        name.text.trim().isNotEmpty;
    return AlertDialog(
      title: Text(widget.account == null ? 'Tambah rekening' : 'Ubah rekening'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: bank,
              maxLength: 40,
              decoration: const InputDecoration(labelText: 'Bank'),
              onChanged: (_) => setState(() {}),
            ),
            TextField(
              controller: number,
              maxLength: 40,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Nomor rekening'),
              onChanged: (_) => setState(() {}),
            ),
            TextField(
              controller: name,
              maxLength: 80,
              decoration: const InputDecoration(labelText: 'Nama pemilik'),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: valid
              ? () => Navigator.pop(context, {
                  'id': id,
                  'bank': bank.text.trim(),
                  'number': number.text.trim(),
                  'name': name.text.trim(),
                  'active': true,
                })
              : null,
          child: const Text('Simpan'),
        ),
      ],
    );
  }
}

class _MasterEntry extends StatelessWidget {
  const _MasterEntry({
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

class SettingsPage extends StatefulWidget {
  const SettingsPage(
    this.api, {
    super.key,
    this.section = 'Pengaturan operasional',
  });
  final Api api;
  final String section;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final name = TextEditingController(),
      address = TextEditingController(),
      rate = TextEditingController(),
      cashTolerance = TextEditingController();
  late Future<Json> config = load();
  Future<List<Json>>? history;
  Future<List<Json>>? backups;
  String itemQuery = '';
  String itemStatus = 'Semua';
  Json? original;
  List<Json> parking = [];
  List<Json> stations = [];
  List<Json> shiftSchedules = [];
  List<Json> loketAccounts = [];
  List<String> methods = [];
  bool qrisAutoEnabled = false;
  List<Json> transferAccounts = [];
  bool busy = false;
  String? feedback;
  bool failed = false;

  Future<Json> load() async {
    final data = await widget.api.settings();
    original = data;
    name.text = data['name'] as String;
    address.text = data['address'] as String;
    rate.text = groupThousands('${data['admissionRate']}');
    cashTolerance.text = groupThousands(
      '${data['cashVarianceTolerance'] ?? 5000}',
    );
    parking = (data['parkingRates'] as List)
        .cast<Json>()
        .map((row) => Map<String, dynamic>.of(row))
        .toList();
    stations = (data['stations'] as List)
        .cast<Json>()
        .map((row) => Map<String, dynamic>.of(row))
        .toList();
    methods = (data['methods'] as List).cast<String>().toList();
    qrisAutoEnabled = data['qrisAutoEnabled'] == true;
    transferAccounts = ((data['transferAccounts'] as List?) ?? [])
        .cast<Json>()
        .map((row) => Map<String, dynamic>.of(row))
        .toList();
    shiftSchedules = ((data['shiftSchedules'] as List?) ?? [])
        .cast<Json>()
        .map((row) => Map<String, dynamic>.of(row))
        .toList();
    if (widget.section == 'Pengaturan operasional') {
      try {
        loketAccounts = (await widget.api.users())
            .where((row) => row['role'] == 'loket' && row['active'] == true)
            .toList();
      } on Failure {
        loketAccounts = [];
      }
    }
    return data;
  }

  Future<void> editShiftSchedule([Json? existing]) async {
    final result = await showDialog<Json>(
      context: context,
      builder: (_) => ShiftScheduleDialog(
        schedule: existing,
        stations: stations
            .where((row) => row['kind'] == 'loket' && row['active'] == true)
            .toList(),
        accounts: loketAccounts,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      final index = shiftSchedules.indexWhere(
        (row) => row['id'] == result['id'],
      );
      if (index < 0) {
        shiftSchedules = [...shiftSchedules, result];
      } else {
        shiftSchedules = [
          for (var i = 0; i < shiftSchedules.length; i++)
            if (i == index) result else shiftSchedules[i],
        ];
      }
    });
  }

  @override
  void dispose() {
    name.dispose();
    address.dispose();
    rate.dispose();
    cashTolerance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final general = widget.section == 'Pengaturan operasional';
    final pageTitle = switch (widget.section) {
      'Tarif tiket masuk' => 'Tiket',
      'Tarif parkir' => 'Parkir',
      'Loket dan pintu masuk' => 'Loket',
      _ => 'Pengaturan',
    };
    return Scaffold(
      body: PageBody(
        title: pageTitle,
        subtitle: 'Master',
        onBack: busy ? null : () => Navigator.pop(context),
        children: [
          queryBody(
            future: config,
            retry: () => setState(() {
              config = load();
            }),
            data: (_) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (general) ...[
                  TextField(
                    controller: name,
                    enabled: !busy,
                    maxLength: 80,
                    decoration: const InputDecoration(labelText: 'Nama lokasi'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: address,
                    enabled: !busy,
                    maxLength: 200,
                    decoration: const InputDecoration(
                      labelText: 'Alamat pada struk',
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Metode bayar',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                  for (final (key, label) in [
                    ('tunai', 'Tunai'),
                    ('qris', 'QRIS'),
                    ('transfer', 'Transfer'),
                  ])
                    SwitchListTile.adaptive(
                      title: Text(label),
                      value: methods.contains(key),
                      onChanged: busy
                          ? null
                          : (value) => setState(() {
                              if (value) {
                                methods.add(key);
                              } else {
                                methods.remove(key);
                              }
                            }),
                    ),
                  SwitchListTile.adaptive(
                    title: const Text('QRIS otomatis'),
                    subtitle: Text(
                      qrisAutoEnabled
                          ? 'QR dinamis dan validasi Notiflow'
                          : 'QR statis, dikonfirmasi petugas loket',
                    ),
                    value: qrisAutoEnabled,
                    onChanged: busy
                        ? null
                        : (value) => setState(() => qrisAutoEnabled = value),
                  ),
                  if (qrisAutoEnabled &&
                      original?['qrisIntegrationConfigured'] != true)
                    const Notice(
                      'Integrasi belum siap',
                      'Payload QRIS dan secret Notiflow perlu diatur di server.',
                      kind: 'warning',
                    ),
                  const SizedBox(height: 14),
                  Panel(
                    outline: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        title('Toleransi kas tutup shift'),
                        const Text(
                          'Selisih di atas batas tetap dicatat dan muncul di notifikasi Owner untuk ditinjau.',
                          style: TextStyle(color: muted, fontSize: 13),
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: cashTolerance,
                          enabled: !busy,
                          keyboardType: TextInputType.number,
                          inputFormatters: const [
                            ThousandsSeparatorInputFormatter(maxDigits: 10),
                          ],
                          decoration: const InputDecoration(
                            isDense: true,
                            labelText: 'Maksimal selisih',
                            prefixText: 'Rp ',
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Panel(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        title('Jadwal shift'),
                        const Text(
                          'Jadwal aktif menentukan siapa yang dapat membuka shift. Shift yang lewat jam selesai tetap bisa ditutup dan akan diberi notifikasi.',
                          style: TextStyle(color: muted, fontSize: 13),
                        ),
                        const SizedBox(height: 8),
                        if (shiftSchedules.isEmpty)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              'Belum diatur. Pembukaan shift masih mengikuti aturan umum.',
                              style: TextStyle(color: muted),
                            ),
                          )
                        else
                          for (final schedule in shiftSchedules)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(schedule['name'] as String),
                              subtitle: Text(
                                '${schedule['startTime']}–${schedule['endTime']} · ${_shiftDaySummary(schedule['days'] as List)} · ${schedule['active'] == true ? 'Aktif' : 'Nonaktif'}',
                              ),
                              trailing: Wrap(
                                spacing: 0,
                                children: [
                                  IconButton(
                                    tooltip: 'Ubah jadwal',
                                    onPressed: busy
                                        ? null
                                        : () => editShiftSchedule(schedule),
                                    icon: const Icon(Icons.edit_outlined),
                                  ),
                                  IconButton(
                                    tooltip: 'Hapus jadwal',
                                    onPressed: busy
                                        ? null
                                        : () => setState(
                                            () =>
                                                shiftSchedules.remove(schedule),
                                          ),
                                    icon: const Icon(
                                      Icons.delete_outline_rounded,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        OutlinedButton.icon(
                          onPressed: busy ? null : () => editShiftSchedule(),
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('Tambah jadwal'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Rekening transfer',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                  for (final account in transferAccounts)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('${account['bank']} · ${account['number']}'),
                      subtitle: Text(account['name'] as String),
                      trailing: Wrap(
                        children: [
                          IconButton(
                            tooltip: 'Ubah rekening',
                            onPressed: busy
                                ? null
                                : () => editTransferAccount(account),
                            icon: const Icon(Icons.edit_outlined),
                          ),
                          IconButton(
                            tooltip: 'Hapus rekening',
                            onPressed: busy
                                ? null
                                : () => setState(
                                    () => transferAccounts.remove(account),
                                  ),
                            icon: const Icon(Icons.delete_outline_rounded),
                          ),
                        ],
                      ),
                    ),
                  OutlinedButton.icon(
                    onPressed: busy ? null : () => editTransferAccount(null),
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('Tambah rekening'),
                  ),
                  const SizedBox(height: 10),
                ],
                if (general) ...[
                  Panel(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        title('Cadangan lokal'),
                        ActionButton(
                          'Buat cadangan',
                          busy ? null : backup,
                          secondary: true,
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Cadangan SQL mencakup database dan bukti pembayaran. Pemulihan perlu bantuan administrator.',
                          style: TextStyle(color: muted, fontSize: 13),
                        ),
                        queryBody(
                          future: backups ??= widget.api.backups(),
                          retry: () => setState(() {
                            backups = widget.api.backups();
                          }),
                          data: (rows) => rows.isEmpty
                              ? const Padding(
                                  padding: EdgeInsets.only(top: 8),
                                  child: Text(
                                    'Belum ada cadangan.',
                                    style: TextStyle(color: muted),
                                  ),
                                )
                              : Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (final row in rows.take(5))
                                      metric(
                                        '${row['name']}',
                                        '${((row['bytes'] as int) / 1024).toStringAsFixed(1)} KB · ${dateWib(row['modifiedAt'] as String)}',
                                      ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                if (widget.section == 'Tarif tiket masuk') ...[
                  TextField(
                    controller: rate,
                    enabled: !busy,
                    keyboardType: TextInputType.number,
                    inputFormatters: const [
                      ThousandsSeparatorInputFormatter(maxDigits: 7),
                    ],
                    decoration: const InputDecoration(
                      labelText: 'Tarif per orang',
                      prefixText: 'Rp ',
                    ),
                  ),
                  const SizedBox(height: 12),
                  metric(
                    'Tarif aktif',
                    '${rupiah(original!['admissionRate'] as int)} / orang',
                  ),
                  _historyPanel('admission'),
                ],
                if (widget.section == 'Tarif parkir' ||
                    widget.section == 'Loket dan pintu masuk') ...[
                  TextField(
                    enabled: !busy,
                    decoration: InputDecoration(
                      labelText: widget.section == 'Tarif parkir'
                          ? 'Cari kategori'
                          : 'Cari stasiun',
                      prefixIcon: const Icon(Icons.search),
                    ),
                    onChanged: (value) =>
                        setState(() => itemQuery = value.trim().toLowerCase()),
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final status in const ['Semua', 'Aktif', 'Nonaktif'])
                        ChoiceChip(
                          label: Text(status),
                          selected: itemStatus == status,
                          onSelected: busy
                              ? null
                              : (_) => setState(() => itemStatus = status),
                        ),
                    ],
                  ),
                  ..._itemRows(widget.section == 'Tarif parkir'),
                  const SizedBox(height: 10),
                  ActionButton(
                    widget.section == 'Tarif parkir'
                        ? 'Tambah kategori'
                        : 'Tambah stasiun',
                    busy ? null : () => editRow(null, null),
                    secondary: true,
                  ),
                  if (widget.section == 'Tarif parkir')
                    _historyPanel('parking'),
                ],
                const SizedBox(height: 12),
                ActionButton(
                  busy ? 'Menyimpan…' : 'Simpan',
                  busy ? null : save,
                ),
              ],
            ),
          ),
          if (feedback != null)
            Notice(
              failed ? 'Belum tersimpan' : 'Informasi server',
              feedback!,
              kind: failed ? 'error' : 'info',
            ),
        ],
      ),
    );
  }

  List<Widget> _itemRows(bool parkingList) {
    final rows = parkingList ? parking : stations;
    final indexed = rows.indexed.where((entry) {
      final row = entry.$2;
      final active = row['active'] == true;
      if (itemStatus == 'Aktif' && !active) return false;
      if (itemStatus == 'Nonaktif' && active) return false;
      if (itemQuery.isNotEmpty &&
          !'${row['name']}'.toLowerCase().contains(itemQuery)) {
        return false;
      }
      return true;
    }).toList();
    if (rows.isEmpty) {
      return const [
        Notice(
          'Belum ada kategori',
          'Tambah kategori parkir.',
          kind: 'warning',
        ),
      ];
    }
    if (indexed.isEmpty) {
      return const [Notice('Tidak ada hasil', 'Ubah filter.', kind: 'plain')];
    }
    return [
      for (final (index, row) in indexed)
        Card(
          child: ListTile(
            title: Text(row['name'] as String),
            subtitle: Text(
              parkingList
                  ? '${rupiah(row['price'] as int)} · ${row['active'] == true ? 'Aktif' : 'Nonaktif'}'
                  : '${row['kind'] == 'loket' ? 'Loket' : 'Pintu masuk'} · ${row['active'] == true ? 'Aktif' : 'Nonaktif'}',
            ),
            leading: Icon(
              row['active'] == true
                  ? Icons.check_circle_outline
                  : Icons.pause_circle_outline,
              color: row['active'] == true ? emerald : muted,
            ),
            trailing: IconButton(
              tooltip: 'Edit',
              icon: const Icon(Icons.edit_outlined),
              onPressed: busy ? null : () => editRow(index, row),
            ),
          ),
        ),
    ];
  }

  Widget _historyPanel(String kind) => queryBody(
    future: history ??= widget.api.tariffHistory(),
    retry: () => setState(() {
      history = widget.api.tariffHistory();
    }),
    data: (rows) {
      final selected = rows.where((row) => row['kind'] == kind).toList();
      if (selected.isEmpty) {
        return const Notice('Riwayat kosong', 'Belum ada perubahan tarif.');
      }
      return Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            title('Riwayat'),
            for (final row in selected.take(20))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(row['name'] as String),
                subtitle: Text(
                  '${dateWib(row['at'] as String)} · ${row['by']}\n${row['before'] ?? 'Baru'} → ${row['after']}',
                ),
                isThreeLine: true,
              ),
          ],
        ),
      );
    },
  );

  Future<void> editRow(int? index, Json? row) async {
    final isParking = widget.section == 'Tarif parkir';
    final result = await showDialog<Json>(
      context: context,
      builder: (_) => ConfigurationDialog(parking: isParking, row: row),
    );
    if (mounted && result != null) {
      setState(() {
        final rows = isParking ? parking : stations;
        if (index == null) {
          rows.add(result);
        } else {
          rows[index] = result;
        }
      });
    }
  }

  Future<void> editTransferAccount(Json? account) async {
    final result = await showDialog<Json>(
      context: context,
      builder: (_) => TransferAccountDialog(account: account),
    );
    if (!mounted || result == null) return;
    setState(() {
      final index = transferAccounts.indexWhere(
        (row) => row['id'] == result['id'],
      );
      if (index < 0) {
        transferAccounts.add(result);
      } else {
        transferAccounts[index] = result;
      }
    });
  }

  Future<void> save() async {
    final entered = parseNominal(rate.text);
    final tolerance = parseNominal(cashTolerance.text);
    if (entered == null ||
        entered < 1 ||
        tolerance == null ||
        tolerance > 1000000000 ||
        name.text.trim().isEmpty ||
        methods.isEmpty) {
      setState(() {
        feedback = 'Periksa nama, tarif, metode, dan toleransi kas.';
        failed = true;
      });
      return;
    }
    final confirmation = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Simpan perubahan?'),
        content: Text(
          widget.section == 'Tarif tiket masuk'
              ? '${rupiah(original!['admissionRate'] as int)} → ${rupiah(entered)} / orang'
              : 'Pengaturan akan diperbarui.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
    if (!mounted || confirmation != true || busy) return;
    setState(() {
      busy = true;
      feedback = null;
    });
    try {
      final updated = await widget.api.saveSettings({
        ...original!,
        'name': name.text.trim(),
        'address': address.text.trim(),
        'admissionRate': entered,
        'parkingRates': parking,
        'stations': stations,
        'methods': methods,
        'cashVarianceTolerance': tolerance,
        'qrisAutoEnabled': qrisAutoEnabled,
        'transferAccounts': transferAccounts,
        'shiftSchedules': shiftSchedules,
      });
      if (mounted) {
        setState(() {
          original = updated;
          failed = false;
          feedback = 'Pengaturan berhasil disimpan.';
          history = widget.api.tariffHistory();
          config = load();
        });
      }
    } on Failure catch (e) {
      if (mounted) {
        setState(() {
          failed = true;
          feedback = e.message;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> backup() async {
    setState(() {
      busy = true;
      feedback = null;
    });
    try {
      final result = await widget.api.backup();
      if (mounted) {
        setState(() {
          feedback =
              'Cadangan tersimpan di folder backup pada server: ${result['file']}';
          failed = false;
          backups = widget.api.backups();
        });
      }
    } on Failure catch (e) {
      if (mounted) {
        setState(() {
          failed = true;
          feedback = e.message;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class ConfigurationDialog extends StatefulWidget {
  const ConfigurationDialog({super.key, required this.parking, this.row});
  final bool parking;
  final Json? row;
  @override
  State<ConfigurationDialog> createState() => _ConfigurationDialogState();
}

String _shiftDaySummary(List days) {
  const labels = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];
  if (days.length == 7) return 'Setiap hari';
  return days
      .whereType<int>()
      .where((day) => day >= 1 && day <= 7)
      .map((day) => labels[day - 1])
      .join(', ');
}

class ShiftScheduleDialog extends StatefulWidget {
  const ShiftScheduleDialog({
    super.key,
    this.schedule,
    required this.stations,
    required this.accounts,
  });
  final Json? schedule;
  final List<Json> stations;
  final List<Json> accounts;

  @override
  State<ShiftScheduleDialog> createState() => _ShiftScheduleDialogState();
}

class _ShiftScheduleDialogState extends State<ShiftScheduleDialog> {
  late final name = TextEditingController(
    text: widget.schedule?['name'] as String? ?? '',
  );
  late TimeOfDay starts = _parseTime(
    widget.schedule?['startTime'] as String? ?? '08:00',
  );
  late TimeOfDay ends = _parseTime(
    widget.schedule?['endTime'] as String? ?? '16:00',
  );
  late Set<int> days =
      ((widget.schedule?['days'] as List?) ?? [1, 2, 3, 4, 5, 6, 7])
          .whereType<int>()
          .toSet();
  late Set<String> stations = ((widget.schedule?['stations'] as List?) ?? [])
      .whereType<String>()
      .toSet();
  late Set<String> users = ((widget.schedule?['users'] as List?) ?? [])
      .whereType<String>()
      .toSet();
  late bool active = widget.schedule?['active'] as bool? ?? true;

  static TimeOfDay _parseTime(String value) {
    final parts = value.split(':');
    return TimeOfDay(hour: int.parse(parts[0]), minute: int.parse(parts[1]));
  }

  static String _formatTime(TimeOfDay value) =>
      '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> chooseTime(bool start) async {
    final value = await showTimePicker(
      context: context,
      initialTime: start ? starts : ends,
      helpText: start ? 'Jam mulai shift' : 'Jam selesai shift',
    );
    if (value == null || !mounted) return;
    setState(() {
      if (start) {
        starts = value;
      } else {
        ends = value;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    const weekdayLabels = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];
    final valid =
        name.text.trim().isNotEmpty &&
        days.isNotEmpty &&
        _formatTime(starts) != _formatTime(ends);
    return AlertDialog(
      title: Text(
        widget.schedule == null ? 'Tambah jadwal shift' : 'Ubah jadwal shift',
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: name,
                maxLength: 50,
                decoration: const InputDecoration(labelText: 'Nama shift'),
                onChanged: (_) => setState(() {}),
              ),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => chooseTime(true),
                      icon: const Icon(Icons.login_rounded),
                      label: Text('Mulai ${_formatTime(starts)}'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => chooseTime(false),
                      icon: const Icon(Icons.logout_rounded),
                      label: Text('Selesai ${_formatTime(ends)}'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text(
                'Hari aktif',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                children: [
                  for (var day = 1; day <= 7; day++)
                    FilterChip(
                      label: Text(weekdayLabels[day - 1]),
                      selected: days.contains(day),
                      onSelected: (selected) => setState(() {
                        if (selected) {
                          days.add(day);
                        } else {
                          days.remove(day);
                        }
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              const Text(
                'Stasiun Loket',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const Text(
                'Kosong berarti semua stasiun Loket.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
              for (final row in widget.stations)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(row['name'] as String),
                  value: stations.contains(row['name']),
                  onChanged: (selected) => setState(() {
                    final station = row['name'] as String;
                    if (selected == true) {
                      stations.add(station);
                    } else {
                      stations.remove(station);
                    }
                  }),
                ),
              const SizedBox(height: 8),
              const Text(
                'Akun Loket',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const Text(
                'Kosong berarti semua akun Loket.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
              for (final row in widget.accounts)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    row['display'] as String? ?? row['user'] as String,
                  ),
                  subtitle: Text(row['user'] as String),
                  value: users.contains(row['user']),
                  onChanged: (selected) => setState(() {
                    final user = row['user'] as String;
                    if (selected == true) {
                      users.add(user);
                    } else {
                      users.remove(user);
                    }
                  }),
                ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Jadwal aktif'),
                value: active,
                onChanged: (value) => setState(() => active = value),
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
          onPressed: valid
              ? () => Navigator.pop(context, {
                  'id': widget.schedule?['id'] as String? ?? requestId(),
                  'name': name.text.trim(),
                  'startTime': _formatTime(starts),
                  'endTime': _formatTime(ends),
                  'days': days.toList()..sort(),
                  'stations': stations.toList()..sort(),
                  'users': users.toList()..sort(),
                  'active': active,
                })
              : null,
          child: const Text('Simpan'),
        ),
      ],
    );
  }
}

class _ConfigurationDialogState extends State<ConfigurationDialog> {
  late final name = TextEditingController(
    text: widget.row?['name'] as String? ?? '',
  );
  late final price = TextEditingController(
    text: groupThousands(widget.row?['price']?.toString() ?? ''),
  );
  late bool active = widget.row?['active'] as bool? ?? true;
  late String kind = widget.row?['kind'] as String? ?? 'loket';
  String? error;
  @override
  void dispose() {
    name.dispose();
    price.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.parking ? 'Kategori parkir' : 'Stasiun operasional'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: name,
            maxLength: widget.parking ? 45 : 60,
            decoration: const InputDecoration(labelText: 'Nama'),
          ),
          const SizedBox(height: 10),
          if (widget.parking)
            TextField(
              controller: price,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Tarif per kendaraan',
                prefixText: 'Rp ',
              ),
              inputFormatters: const [
                ThousandsSeparatorInputFormatter(maxDigits: 7),
              ],
            )
          else
            DropdownButtonFormField<String>(
              initialValue: kind,
              decoration: const InputDecoration(labelText: 'Jenis stasiun'),
              items: const [
                DropdownMenuItem(value: 'loket', child: Text('Loket')),
                DropdownMenuItem(value: 'validasi', child: Text('Pintu masuk')),
              ],
              onChanged: (value) => setState(() => kind = value!),
            ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('Aktif'),
            value: active,
            onChanged: (value) => setState(() => active = value),
          ),
          if (error != null) Text(error!, style: const TextStyle(color: red)),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Batal'),
      ),
      FilledButton(
        onPressed: () {
          final amount = parseNominal(price.text);
          if (name.text.trim().isEmpty ||
              (widget.parking && (amount == null || amount > 1000000))) {
            setState(() => error = 'Periksa nama dan tarif.');
            return;
          }
          Navigator.pop(context, {
            'name': name.text.trim(),
            'active': active,
            if (widget.parking) 'price': amount,
            if (!widget.parking) 'kind': kind,
          });
        },
        child: const Text('Gunakan'),
      ),
    ],
  );
}

class UsersPage extends StatefulWidget {
  const UsersPage(this.api, {super.key});
  final Api api;
  @override
  State<UsersPage> createState() => _UsersPageState();
}

class _UsersPageState extends State<UsersPage> {
  late Future<List<Json>> users = widget.api.users();
  String query = '';
  String roleFilter = 'Semua';
  String statusFilter = 'Semua';
  Future<void> edit(Json? row) async {
    try {
      final settings = await widget.api.settings();
      if (!mounted) return;
      final saved = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => UserForm(
            widget.api,
            row,
            (settings['stations'] as List).cast<Json>(),
          ),
        ),
      );
      if (saved == true && mounted) {
        setState(() {
          users = widget.api.users();
        });
      }
    } on Failure catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'Akun',
      subtitle: 'Pengguna',
      onBack: () => Navigator.pop(context),
      footer: ActionButton('Tambah akun', () => edit(null)),
      children: [
        TextField(
          decoration: const InputDecoration(
            labelText: 'Cari akun',
            prefixIcon: Icon(Icons.search),
          ),
          onChanged: (value) =>
              setState(() => query = value.trim().toLowerCase()),
        ),
        const Text('Peran', style: TextStyle(color: muted, fontSize: 12)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final role in const ['Semua', 'Loket', 'Validasi', 'Owner'])
              ChoiceChip(
                label: Text(role),
                selected: roleFilter == role,
                onSelected: (_) => setState(() => roleFilter = role),
              ),
          ],
        ),
        const Text('Status', style: TextStyle(color: muted, fontSize: 12)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final status in const ['Semua', 'Aktif', 'Nonaktif'])
              ChoiceChip(
                label: Text(status),
                selected: statusFilter == status,
                onSelected: (_) => setState(() => statusFilter = status),
              ),
          ],
        ),
        queryBody(
          future: users,
          retry: () => setState(() {
            users = widget.api.users();
          }),
          data: (rows) {
            final selected = rows.where((row) {
              final role = Role.values.byName(row['role'] as String);
              if (roleFilter != 'Semua' && role.label != roleFilter) {
                return false;
              }
              final active = row['active'] == true;
              if (statusFilter == 'Aktif' && !active) return false;
              if (statusFilter == 'Nonaktif' && active) return false;
              return '${row['user']} ${row['display']}'.toLowerCase().contains(
                query,
              );
            }).toList();
            if (selected.isEmpty) {
              return const Notice('Akun kosong', 'Ubah filter.', kind: 'plain');
            }
            return Panel(
              child: Column(
                children: [
                  for (final row in selected)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(row['display'] as String),
                      subtitle: Text(
                        '${row['user']} · ${Role.values.byName(row['role'] as String).label} · ${row['station'] ?? 'Default'}',
                      ),
                      trailing: Text(
                        row['active'] == true ? 'Aktif' : 'Nonaktif',
                        style: TextStyle(
                          color: row['active'] == true ? emerald : muted,
                        ),
                      ),
                      onTap: () => edit(row),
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

class UserForm extends StatefulWidget {
  const UserForm(this.api, this.row, this.stations, {super.key});
  final Api api;
  final Json? row;
  final List<Json> stations;
  @override
  State<UserForm> createState() => _UserFormState();
}

class _UserFormState extends State<UserForm> {
  late final user = TextEditingController(
    text: widget.row?['user'] as String? ?? '',
  );
  late final display = TextEditingController(
    text: widget.row?['display'] as String? ?? '',
  );
  final password = TextEditingController();
  late Role role = Role.values.byName(
    widget.row?['role'] as String? ?? 'loket',
  );
  late bool active = widget.row?['active'] as bool? ?? true;
  late String station = widget.row?['station'] as String? ?? '';
  bool busy = false;
  String? error;
  @override
  void dispose() {
    user.dispose();
    display.dispose();
    password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final choices = widget.stations
        .where((s) => s['kind'] == role.name)
        .toList();
    return Scaffold(
      body: PageBody(
        title: widget.row == null ? 'Tambah akun' : 'Edit akun',
        subtitle: 'Akun',
        onBack: busy ? null : () => Navigator.pop(context),
        footer: ActionButton(
          busy ? 'Menyimpan…' : 'Simpan',
          busy ? null : save,
        ),
        children: [
          TextField(
            controller: user,
            enabled: widget.row == null && !busy,
            decoration: const InputDecoration(labelText: 'Username'),
          ),
          TextField(
            controller: display,
            enabled: !busy,
            decoration: const InputDecoration(labelText: 'Nama'),
          ),
          DropdownButtonFormField<Role>(
            initialValue: role,
            decoration: const InputDecoration(labelText: 'Peran'),
            items: [
              for (final value in Role.values)
                DropdownMenuItem(value: value, child: Text(value.label)),
            ],
            onChanged: busy
                ? null
                : (value) => setState(() {
                    role = value!;
                    station = '';
                  }),
          ),
          if (role != Role.owner)
            DropdownButtonFormField<String>(
              key: ValueKey(role),
              initialValue: choices.any((s) => s['name'] == station)
                  ? station
                  : '',
              decoration: const InputDecoration(labelText: 'Tugas di'),
              items: [
                const DropdownMenuItem(
                  value: '',
                  child: Text('Stasiun default'),
                ),
                for (final s in choices)
                  DropdownMenuItem(
                    value: s['name'] as String,
                    child: Text(s['name'] as String),
                  ),
              ],
              onChanged: busy
                  ? null
                  : (value) => setState(() => station = value!),
            ),
          TextField(
            controller: password,
            enabled: !busy,
            obscureText: true,
            decoration: InputDecoration(
              labelText: widget.row == null
                  ? 'Kata sandi awal'
                  : 'Kata sandi baru (opsional)',
              helperText: 'Minimum 14 karakter.',
            ),
          ),
          SwitchListTile.adaptive(
            title: const Text('Akun aktif'),
            value: active,
            onChanged: busy ? null : (value) => setState(() => active = value),
          ),
          if (error != null)
            Notice('Tidak dapat menyimpan', error!, kind: 'error'),
        ],
      ),
    );
  }

  Future<void> save() async {
    if (user.text.trim().length < 2 ||
        display.text.trim().isEmpty ||
        ((widget.row == null || password.text.isNotEmpty) &&
            password.text.length < 14)) {
      setState(() => error = 'Periksa data akun.');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(active ? 'Simpan akun?' : 'Nonaktifkan akun?'),
        content: const Text('Sesi lama berakhir. Riwayat tetap tersimpan.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.api.saveUser({
        'user': user.text.trim(),
        'display': display.text.trim(),
        'role': role.name,
        'active': active,
        'station': station.isEmpty ? null : station,
        'password': password.text,
        'newAccount': widget.row == null,
      });
      if (mounted) Navigator.pop(context, true);
    } on Failure catch (e) {
      if (mounted) setState(() => error = e.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class AuditPage extends StatefulWidget {
  const AuditPage(this.api, {super.key});
  final Api api;
  @override
  State<AuditPage> createState() => _AuditPageState();
}

class _AuditPageState extends State<AuditPage> {
  late Future<List<Json>> records = widget.api.audit();
  String filter = '';
  String period = 'Semua';
  String action = 'Semua';

  static const groups = {
    'Pembayaran': [
      'Pembayaran',
      'Verifikasi',
      'Validasi',
      'Cetak',
      'Pemindaian',
    ],
    'Transaksi': [
      'Pembayaran',
      'Verifikasi',
      'Validasi',
      'Cetak',
      'Pemindaian',
      'Koreksi',
      'Void',
    ],
    'Pengaturan': [
      'Pengaturan',
      'Tarif',
      'Kategori',
      'Stasiun',
      'Metode',
      'Nama',
      'Alamat',
      'Perubahan akun',
      'Akun',
    ],
    'Cadangan': ['Cadangan'],
  };

  @override
  Widget build(BuildContext context) => Scaffold(
    body: PageBody(
      title: 'Audit',
      subtitle: 'Riwayat perubahan',
      onBack: () => Navigator.pop(context),
      children: [
        TextField(
          decoration: const InputDecoration(
            labelText: 'Cari audit',
            prefixIcon: Icon(Icons.search),
          ),
          onChanged: (value) => setState(() => filter = value.toLowerCase()),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final option in const [
              'Semua',
              'Hari ini',
              '7 hari',
              '30 hari',
            ])
              ChoiceChip(
                label: Text(option),
                selected: period == option,
                onSelected: (_) => setState(() => period = option),
              ),
          ],
        ),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final option in const [
              'Semua',
              'Pembayaran',
              'Transaksi',
              'Pengaturan',
              'Cadangan',
            ])
              ChoiceChip(
                label: Text(option),
                selected: action == option,
                onSelected: (_) => setState(() => action = option),
              ),
          ],
        ),
        queryBody(
          future: records,
          retry: () => setState(() {
            records = widget.api.audit();
          }),
          data: (rows) {
            final selected = rows.where((row) {
              if (!'${row['user']} ${row['action']} ${row['reference']}'
                  .toLowerCase()
                  .contains(filter)) {
                return false;
              }
              if (action != 'Semua') {
                final text = row['action'] as String;
                if (!(groups[action] ?? const []).any(text.contains)) {
                  return false;
                }
              }
              if (period != 'Semua') {
                final days = wibDaysAgo(row['at'] as String);
                if (period == 'Hari ini' && days != 0) return false;
                if (period == '7 hari' && (days < 0 || days > 6)) {
                  return false;
                }
                if (period == '30 hari' && (days < 0 || days > 29)) {
                  return false;
                }
              }
              return true;
            }).toList();
            if (selected.isEmpty) {
              return const Notice(
                'Kosong',
                'Belum ada aktivitas.',
                kind: 'plain',
              );
            }
            return Panel(
              child: Column(
                children: [
                  for (final row in selected.take(300))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(row['action'] as String),
                      subtitle: Text(
                        '${timeWib(row['at'] as String)} · ${row['user']}\n${row['reference']}',
                      ),
                      isThreeLine: true,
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
