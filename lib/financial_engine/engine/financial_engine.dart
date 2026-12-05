import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/financial_event.dart';
import '../models/client.dart';
import '../models/wallet.dart';
import '../models/wallet_source.dart';
import '../policy/source_catalog.dart';
import 'local_store.dart';
import 'backup_service.dart';
import '../../core/services/debt_reminder_scheduler.dart';
import '../../core/services/transaction_notifier.dart';
import '../../core/utils/message_fingerprint.dart';

/// المصدر الوحيد لتحديث أي رصيد. أي شاشة عايزة تعدّل حاجة (بوكيت، ديون،
/// رصيد محفظة) لازم تعدي من هنا، مش تلمس أي state تاني مباشرة.
///
/// دمج InstaPay مع SMS البنك الأهلي لا يتم تلقائيًا بالمبلغ والتوقيت فقط؛
/// يتطلب مرجعًا غير فارغ ومتطابقًا، مع توافق المحفظة والاتجاه. المطابقة
/// الضعيفة تظل حدثين مستقلين حمايةً من إسقاط معاملات مالية صحيحة.
class FinancialEngine extends ChangeNotifier {
  final LocalStore _store;

  /// إشعارات تأكيد العمليات وتذكير الديون — اختيارية (null في الاختبارات
  /// القديمة)، فمفيش أي كود قديم بيتأثر. الفشل فيهم مش بيأثر على المنطق
  /// المالي أبدًا (fire-and-forget).
  final TransactionNotifier? _notifier;
  final DebtReminderScheduler? _reminders;

  FinancialEngine(
    this._store, {
    TransactionNotifier? notifier,
    DebtReminderScheduler? reminderScheduler,
  })  : _notifier = notifier,
        _reminders = reminderScheduler;

  /// أقصى عدد معاملات يقدر المستخدم يتراجع عنها (آخر N في الـ timeline)
  static const undoWindow = 5;

  /// نافذة تأكيد الإشعار: معاملة أقدم من كده (مثلًا اتقرأت من رسائل قديمة)
  /// مبتبعتش إشعار "تم الخصم" كأنها لسه حاصلة.
  static const _notifyFreshness = Duration(minutes: 15);

  /// آخر المعاملات المحذوفة عبر التراجع (كل عنصر = معاملة، أو زوج تحويل).
  final List<List<FinancialEvent>> _recentlyDeleted = [];

  /// محافظ اتحذفت نهائيًا: أي حدث بيتحسب عليها (حتى الأحداث القديمة اللي
  /// من غير walletId والمربوطة بمحفظة افتراضية) بيتتجاهل في الأرصدة، عشان
  /// رسالة SMS جديدة ما ترجّعش "رصيد شبح" في صافي الثروة.
  Set<String> _deletedWalletIds = {};

  /// نافذة اكتشاف "نفس الإشعار/الرسالة اتكرر" من نفس المصدر (أندرويد
  /// بيعيد نشر إشعارات/يعيد تسليم رسائل أحيانًا)
  static const _repostWindow = Duration(seconds: 90);

  /// أقصى نافذة زمنية لمطابقة مرجع متطابق بين InstaPay والبنك الأهلي.
  static const _crossSourceMergeWindow = Duration(minutes: 2);

  final List<FinancialEvent> events = [];

  /// Backward-compat — الـ tests القديمة تمرر FinancialSource مباشرة.
  Future<void> setWalletBalanceManuallyBySource(
      FinancialSource source, double value) async {
    await setWalletBalanceManually(legacySourceToWalletId(source), value);
  }

  /// I1: الرصيد مفتاحه walletId (String) بدل FinancialSource (enum)
  final Map<String, double?> walletBalances = {};

  /// الـ wallets والـ sources المرتبطة بهم (بتُحمَّل من LocalStore)
  final List<Wallet> wallets = [];
  final List<WalletSource> walletSources = [];
  final List<Client> clients = [];
  final List<DebtTransaction> debtTransactions = [];
  final List<PocketAdjustmentRow> pocketHistory = [];
  double pocketBalance = 0;
  Map<String, FinancialEventType> _learningMemory = {};

  bool _loaded = false;
  bool get isLoaded => _loaded;

  Future<void> load() async {
    // P2-2 (تقرير أداء نوفمبر 2026): القراءات التمنية دي كلها من مفاتيح
    // SharedPreferences مستقلة تمامًا عن بعضها، وكانت بتتنفذ واحدة ورا
    // التانية (كل await بيستنى اللي قبله يخلص) رغم إنها مش محتاجة ده.
    // بنبدأهم كلهم هنا من غير await - بيشتغلوا بالتوازي فورًا - وبعدين
    // بنستناهم واحد واحد بس وقت ما المنطق محتاج نتيجته فعليًا. السلوك
    // والترتيب المنطقي زي ما هو بالظبط، التنفيذ بس بقى متوازي.
    final walletsFuture = _store.loadWallets();
    final walletSourcesFuture = _store.loadWalletSources();
    final deletedIdsFuture = _store.loadDeletedWalletIds();
    final eventsFuture = _store.loadEvents();
    final clientsFuture = _store.loadClients();
    final debtTransactionsFuture = _store.loadDebtTransactions();
    final pocketFuture = _store.loadPocketAdjustments();
    final learningFuture = _store.loadLearningMemory();

    // المحافظ + قائمة المحذوفات الأول، عشان أول حساب للأرصدة يتجاهل
    // المحافظ المحذوفة صح.
    wallets
      ..clear()
      ..addAll(await walletsFuture);
    walletSources
      ..clear()
      ..addAll(await walletSourcesFuture);
    // لو نسخة احتياطية رجّعت محفظة بنفس الـ id، مبقاش لازم نتجاهلها.
    _deletedWalletIds = (await deletedIdsFuture)
        .where((id) => !wallets.any((w) => w.id == id))
        .toSet();

    final storedEvents = await eventsFuture;
    events
      ..clear()
      ..addAll(storedEvents);
    _recomputeWallets();

    clients
      ..clear()
      ..addAll(await clientsFuture);

    debtTransactions
      ..clear()
      ..addAll(await debtTransactionsFuture);

    pocketHistory
      ..clear()
      ..addAll(await pocketFuture);
    pocketBalance = pocketHistory.fold(0.0, (s, a) => s + a.delta);

    _learningMemory = await learningFuture;

    _recentlyDeleted.clear();
    _loaded = true;
    notifyListeners();

    // إعادة جدولة تذكيرات الديون (idempotent — نفس الـ id بيستبدل القديم).
    // مهمة بعد استعادة نسخة احتياطية أو تغيير الجهاز.
    for (final t in List<DebtTransaction>.of(debtTransactions)) {
      if (t.dueDate != null) _scheduleReminder(t);
    }
  }

  /// I1: بيحسب رصيد كل محفظة بالـ walletId بدل الـ source enum.
  ///
  /// للأحداث القديمة (walletId = null): نرجع للـ source-based logic القديمة
  /// كـ backward compat مؤقت (سيُزال في مرحلة لاحقة بعد migration كاملة).
  ///
  /// نفس القواعد القديمة: confidence >= 85، balanceAfter كـ anchor.
  void _recomputeWallets() {
    walletBalances.clear();

    final chronological = events.reversed;
    for (final e in chronological) {
      if (e.confidence < 85) continue;

      // تحديد الـ walletId الفعلي للحدث
      String? wId = e.walletId;

      // Backward compat للأحداث القديمة (قبل migration)
      if (wId == null) {
        if (e.source == FinancialSource.vodafoneCash) {
          wId = kLegacyWalletIdVf;
        } else if (e.source == FinancialSource.alAhlyBank ||
            e.source == FinancialSource.instaPay) {
          wId = kLegacyWalletIdNbe;
        } else {
          continue; // manual / unmapped — مش بيدخل في حسابات الرصيد
        }
      }
      if (wId == kUnmappedWalletId) continue;
      if (_deletedWalletIds.contains(wId)) continue;

      if (e.balanceAfter != null) {
        walletBalances[wId] = e.balanceAfter;
        continue;
      }
      if (e.amount == null) continue;
      double? delta;
      // I4: walletTransfer أنواعه الجديدة تؤثر على الرصيد لكن مش على income/expense
      if (e.eventType == FinancialEventType.walletTransferIn) {
        delta = e.amount; // إضافة للمحفظة المستهدفة
      } else if (e.eventType == FinancialEventType.walletTransferOut) {
        delta = -e.amount!; // خصم من المحفظة المصدر
      } else if (isIncomingEventType(e.eventType)) {
        delta = e.amount;
      } else if (isOutgoingEventType(e.eventType)) {
        delta = -e.amount!;
      }
      if (delta == null) continue;
      walletBalances[wId] = (walletBalances[wId] ?? 0) + delta;
    }
  }

  /// طابور واحد لكل كتابة بتلمس التخزين المحلي للمحرك - أحداث واردة
  /// (SMS/Notification) أو استعادة نسخة احتياطية. يمنع أي عمليتين
  /// متزامنتين من قراءة نفس الحالة ثم الكتابة فوق بعضهما، أيًا كان
  /// مصدرهم.
  Future<void> _writeTail = Future<void>.value();

  /// R1: نقطة واحدة لأي عملية لازم تتسلسل مع باقي الكتابات - بديل
  /// generalised لما كان اسمه _ingestTail وكان مقصور على ingest() بس.
  /// _ingestSerial وrestoreBackup الاتنين بيعدّوا من هنا دلوقتي، فمفيش
  /// مسار بيكتب على LocalStore من غير ما ياخد دوره في الطابور.
  Future<T> _enqueue<T>(Future<T> Function() task) {
    final completer = Completer<T>();
    _writeTail = _writeTail.then((_) async {
      try {
        completer.complete(await task());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  /// أي حدث مالي جديد لازم يعدي من طابور الكتابة المتسلسل.
  Future<void> ingest(FinancialEvent event) => _enqueue(() => _ingestSerial(event));

  /// R1: استعادة نسخة احتياطية - بتتسلسل مع ingest() في نفس الطابور
  /// عشان رسالة SMS توصل بالظبط وقت الاستعادة ما تضيعش أو تتكتب فوقها
  /// (كانت importBackup قبل كده بتكتب على LocalStore مباشرة من برّه أي
  /// طابور، فكان ممكن يحصل race مع ingest حي). بعد نجاح الاستيراد، بنعمل
  /// load() كمان جوه نفس الدور في الطابور، عشان أي ingest واصل في
  /// نفس اللحظة ينتظر لحد ما الحالة في الذاكرة تتحدث بالكامل من الاستعادة
  /// الأول، بدل ما يتنفذ على حالة نص مُستعادة.
  Future<BackupRestoreResult> restoreBackup(
    BackupService backupService,
    String backupText,
  ) {
    return _enqueue(() async {
      final result = await backupService.importBackup(backupText);
      await load();
      return result;
    });
  }

  Future<void> _ingestSerial(FinancialEvent event) async {
    final learned = _applyLearning(event);

    if (_isDuplicateRepost(learned)) {
      return; // نفس الرسالة اتكررت (أندرويد بيعيد تسليم إشعارات/رسائل أحيانًا)
    }

    if (await _tryReconcile(learned)) {
      _recomputeWallets();
      notifyListeners();
      _maybeNotify(events.first); // الحدث المدموج بيتحط في أول القايمة
      return;
    }

    _insertEventChronologically(learned);
    await _store.upsertEvent(learned);
    _recomputeWallets();
    notifyListeners();
    _maybeNotify(learned);
  }

  /// إشعار تأكيد لعملية مؤكدة بس. بنتجاهل: ثقة أقل من 95 (لسه محتاجة
  /// مراجعة)، أنواع مش إيداع/خصم (تعديل يدوي، تحويل داخلي، غير معروف)،
  /// العمليات اليدوية (المستخدم لسه عاملها بنفسه جوه التطبيق)، العمليات
  /// القديمة، والعمليات غير المربوطة بمحفظة (مفيش رصيد اتغيّر فعلًا).
  void _maybeNotify(FinancialEvent e) {
    final notifier = _notifier;
    if (notifier == null) return;
    if (e.confidence < 95) return;
    if (!isIncomingEventType(e.eventType) && !isOutgoingEventType(e.eventType)) return;
    if (e.metadata['manual'] == true) return;
    if (e.walletId == kUnmappedWalletId) return;
    if (DateTime.now().difference(e.timestamp) > _notifyFreshness) return;

    final walletId = e.walletId ?? legacySourceToWalletId(e.source);
    final walletName = wallets.where((w) => w.id == walletId).map((w) => w.name).firstOrNull;
    unawaited(notifier.notifyTransaction(e, walletName: walletName));
  }

  void _insertEventChronologically(FinancialEvent event) {
    // القائمة مرتبة بالأحدث أولًا. نُبقي ترتيب الوصول ثابتًا عند تساوي الوقت.
    final index = events.indexWhere((existing) => existing.timestamp.isBefore(event.timestamp));
    if (index == -1) {
      events.add(event);
    } else {
      events.insert(index, event);
    }
  }

  bool _isTwinSource(FinancialSource a, FinancialSource b) {
    return (a == FinancialSource.instaPay && b == FinancialSource.alAhlyBank) ||
        (a == FinancialSource.alAhlyBank && b == FinancialSource.instaPay);
  }

  /// بيدور على حدث "توأم" (إشعار InstaPay <-> رسالة SMS البنك الأهلي)
  /// بنفس المبلغ تقريبًا وفي نفس نافذة الدمج (دقيقتين)، ويدمجهم في حدث
  /// واحد موثوق بدل ما يتحسبوا مرتين أو يتعرضوا للمراجعة مرتين منفصلتين.
  Future<bool> _tryReconcile(FinancialEvent newEvent) async {
    if (newEvent.amount == null) return false;
    if (newEvent.source != FinancialSource.instaPay &&
        newEvent.source != FinancialSource.alAhlyBank) {
      return false;
    }

    final matchIndex = events.indexWhere((e) {
      if (!_isTwinSource(e.source, newEvent.source)) return false;
      if (e.amount == null) return false;
      if ((e.amount! - newEvent.amount!).abs() > 0.01) return false;
      if (newEvent.timestamp.difference(e.timestamp).abs() > _crossSourceMergeWindow) return false;
      if (e.metadata['reconciled'] == true) return false;
      // لو الاتنين عندهم رقم مرجعي، لازم يتطابقوا - ده أقوى دليل إنهم
      // مش نفس المعاملة (الحالة اللي كانت بتسبب دمج خاطئ). لكن إشعارات
      // InstaPay غالبًا من غير رقم مرجعي أصلًا (زي "تم استلام 500 جنيه")
      // وده الاستخدام الأساسي للدمج - فلو أي طرف من غير مرجع، منرفضش
      // بس على أساس كده ونكمل نعتمد على تطابق المبلغ+التوقيت+المصدر
      // التوأم زي ما كان قبل الإصلاح.
      final existingReference = e.reference?.trim();
      final incomingReference = newEvent.reference?.trim();
      if (existingReference != null && existingReference.isNotEmpty &&
          incomingReference != null && incomingReference.isNotEmpty &&
          existingReference != incomingReference) {
        return false;
      }
      if (e.walletId != null && newEvent.walletId != null && e.walletId != newEvent.walletId) {
        return false;
      }
      // لو الاتجاه معروف في الاتنين ومختلف، مش نفس المعاملة
      if (e.eventType != FinancialEventType.unknown &&
          newEvent.eventType != FinancialEventType.unknown &&
          isIncomingEventType(e.eventType) != isIncomingEventType(newEvent.eventType)) {
        return false;
      }
      return true;
    });

    if (matchIndex == -1) return false;

    final existing = events[matchIndex];
    final bankEvent = existing.source == FinancialSource.alAhlyBank ? existing : newEvent;
    final instaEvent = existing.source == FinancialSource.instaPay ? existing : newEvent;
    final earlier =
        bankEvent.timestamp.isBefore(instaEvent.timestamp) ? bankEvent.timestamp : instaEvent.timestamp;

    // البنك الأهلي بيديّنا تفاصيل أدق (مرجع/تاجر/شخص) - نفضله كمصدر
    // البيانات، بس بنسجل الحدث المدموج تحت InstaPay لأنه ده اللي المستخدم
    // فعليًا شايفه كمحفظة في التطبيق.
    final merged = FinancialEvent(
      id: generateEventId(),
      source: FinancialSource.instaPay,
      eventType: bankEvent.eventType != FinancialEventType.unknown ? bankEvent.eventType : instaEvent.eventType,
      amount: bankEvent.amount ?? instaEvent.amount,
      balanceAfter: bankEvent.balanceAfter ?? instaEvent.balanceAfter,
      merchant: bankEvent.merchant ?? instaEvent.merchant,
      person: bankEvent.person ?? instaEvent.person,
      reference: bankEvent.reference ?? instaEvent.reference,
      timestamp: earlier,
      walletId: instaEvent.walletId ?? bankEvent.walletId,
      confidence: 99,
      rawMessage: 'InstaPay: ${instaEvent.rawMessage}\n---\nالبنك الأهلي: ${bankEvent.rawMessage}',
      rawSource: '${instaEvent.rawSource} + ${bankEvent.rawSource}',
      metadata: {
        'reconciled': true,
        'mergedFrom': [instaEvent.id, bankEvent.id],
      },
    );

    events.removeAt(matchIndex);
    _insertEventChronologically(merged);
    await _store.replaceEventsWithMerged(
      removeIds: {existing.id, newEvent.id},
      merged: merged,
    );
    return true;
  }

  /// لو سبق وصححنا رسالة بنفس "الشكل" (نفس النص من غير الأرقام)، نطبق
  /// نفس التصنيف تلقائي على أي رسالة جديدة شبهها.
  FinancialEvent _applyLearning(FinancialEvent event) {
    if (event.eventType != FinancialEventType.unknown && event.confidence >= 85) return event;
    final fingerprint = MessageFingerprint.of(event.rawMessage);
    final learnedType = _learningMemory[fingerprint];
    if (learnedType == null) return event;
    return event.copyWith(
      eventType: learnedType,
      confidence: 95,
      metadata: {...event.metadata, 'appliedFromLearning': true},
    );
  }

  /// رسالة بنفس النص تقريبًا من نفس المصدر وصلت قبل كده بثواني قليلة -
  /// على الأغلب نفس الرسالة اتكررت، مش معاملة جديدة فعلًا.
  ///
  /// Bug Fix: التعديل اليدوي (manualAdjustment) لازم يتستثنى تمامًا من
  /// الفحص ده. كل تعديل يدوي بيتسجل بنفس rawMessage الثابت ('تعديل يدوي
  /// للرصيد') وبـ amount = null (بيحط balanceAfter بس مش amount)، فلو
  /// المستخدم عدّل رصيد نفس المحفظة أكتر من مرة خلال 90 ثانية (زي أي حد
  /// بيصلّح رقم غلط بسرعة، أو حتى تيست بيعمل كذا نداء ورا بعض)، كان بيتحسب
  /// "نفس الرسالة اتكررت" وبيتجاهل بالكامل - فأول قيمة اتحطت تفضل عالقة
  /// للأبد وأي تعديل بعدها بيضيع من غير أي رسالة خطأ. التعديل اليدوي فعل
  /// مقصود من المستخدم دايمًا، مش إشعار ممكن يتكرر بالغلط، فمينفعش يتفلتر
  /// كـ repost أبدًا.
  bool _isDuplicateRepost(FinancialEvent newEvent) {
    if (newEvent.eventType == FinancialEventType.manualAdjustment) return false;
    // نفس المنطق للمعاملة اليدوية (recordManualTransaction): المستخدم ممكن
    // يسجّل "إيداع 100" مرتين بنفس الملاحظة خلال 90 ثانية عن قصد، وده مش
    // إشعار اتكرر بالغلط.
    if (newEvent.metadata['manual'] == true) return false;

    // P1-2 (تقرير أداء نوفمبر 2026): قبل كده كان بيمرّ على كل حدث في
    // الحساب كله (events.any) مع كل رسالة واردة، حتى لو الحدث ده من سنة.
    // events مرتبة تنازليًا بالتوقيت (_insertEventChronologically)، فبمجرد
    // ما نعدّي من فوق نافذة الـ90 ثانية لتحتها منعدّش نرجع نلاقي حاجة
    // جواها تاني - نوقف المسح فورًا. الحساب بالموضع الزمني الفعلي
    // لـ newEvent، مش بافتراض إنه أحدث حاجة في القايمة، عشان يفضل صحيح
    // حتى لو الحدث ده جاي متأخر من الطابور الدائم (PendingQueue) بعد ما
    // التطبيق كان مقفول فترة.
    final windowStart = newEvent.timestamp.subtract(_repostWindow);
    final windowEnd = newEvent.timestamp.add(_repostWindow);
    for (final e in events) {
      if (e.timestamp.isAfter(windowEnd)) continue; // لسه أحدث من النافذة
      if (e.timestamp.isBefore(windowStart)) break; // عدّينا تحت النافذة خالص
      if (e.source != newEvent.source) continue;
      if (newEvent.reference != null && e.reference != null) {
        if (newEvent.reference == e.reference) return true;
        continue;
      }
      if (newEvent.amount != null &&
          e.amount != null &&
          (newEvent.amount! - e.amount!).abs() > 0.01) {
        continue;
      }
      if (e.rawMessage == newEvent.rawMessage) return true;
    }
    return false;
  }

  /// Backward-compat getter — الـ tests القديمة تستخدم walletBalance[FinancialSource.x].
  /// بعد I1 الـ source of truth هو walletBalances (keyed by walletId string).
  Map<FinancialSource, double?> get walletBalance => {
    FinancialSource.vodafoneCash: walletBalances[kLegacyWalletIdVf],
    FinancialSource.alAhlyBank:   walletBalances[kLegacyWalletIdNbe],
    FinancialSource.instaPay:     walletBalances[kLegacyWalletIdNbe],
    FinancialSource.manual:       null,
  };

  /// I1: مجموع أرصدة كل المحافظ النشطة (غير المؤرشفة)
  double get walletsTotal {
    double total = 0;
    for (final entry in walletBalances.entries) {
      if (entry.key == kUnmappedWalletId) continue;
      total += entry.value ?? 0;
    }
    return total;
  }

  /// رصيد محفظة معينة بـ walletId
  double? balanceForWallet(String walletId) => walletBalances[walletId];

  // ---------------------------------------------------------------------
  // ديون: عميل + معاملات جواه (مش List مفلطحة)
  // ---------------------------------------------------------------------

  // ملحوظة مهمة: كل الإجماليات هنا بتستثني الديون اللي لسه "ما اتسلّمتش"
  // (delivered == false) عمدًا. دين مسجّل بس كمجرد تذكير، مفيش فلوس
  // اتحركت فعليًا بسببه، فمنطقيًا ما ينفعش يأثر على صافي الثروة أو
  // إجمالي الديون الفعلي لحد ما يتأكد إنه اتسلّم.

  double theyOweUsTotal(String clientId) => debtTransactions
      .where((t) => t.clientId == clientId && t.direction == DebtEntryDirection.theyOweUs && t.delivered)
      .fold(0.0, (s, t) => s + t.amount);

  double weOweThemTotal(String clientId) => debtTransactions
      .where((t) => t.clientId == clientId && t.direction == DebtEntryDirection.weOweThem && t.delivered)
      .fold(0.0, (s, t) => s + t.amount);

  /// الصافي لعميل واحد - موجب يعني هو مديون لينا، سالب يعني احنا مديونين له
  double clientNet(String clientId) => theyOweUsTotal(clientId) - weOweThemTotal(clientId);

  List<DebtTransaction> transactionsForClient(String clientId) =>
      debtTransactions.where((t) => t.clientId == clientId).toList()
        ..sort((a, b) => b.timestamp.compareTo(a.timestamp));

  /// إجمالي "كام لينا عند كل العملاء" على مستوى التطبيق كله
  double get moneyOwedToMe => debtTransactions
      .where((t) => t.direction == DebtEntryDirection.theyOweUs && t.delivered)
      .fold(0.0, (s, t) => s + t.amount);

  /// إجمالي "كام علينا لكل العملاء" على مستوى التطبيق كله
  double get moneyIOwe => debtTransactions
      .where((t) => t.direction == DebtEntryDirection.weOweThem && t.delivered)
      .fold(0.0, (s, t) => s + t.amount);

  double get netWorth => pocketBalance + walletsTotal + moneyOwedToMe - moneyIOwe;

  Future<void> addClient(Client client) async {
    clients.insert(0, client);
    await _store.upsertClient(client);
    notifyListeners();
  }

  /// تعديل اسم/ملاحظات العميل - المعاملات مرتبطة بـ clientId ثابت،
  /// فمش محتاجة أي تحديث لما نغيّر الاسم بس.
  Future<void> updateClient(String id, {String? name, String? notes}) async {
    final index = clients.indexWhere((c) => c.id == id);
    if (index == -1) return;
    final current = clients[index];
    final updated = Client(
      id: current.id,
      name: name ?? current.name,
      notes: notes ?? current.notes,
      createdAt: current.createdAt,
    );
    clients[index] = updated;
    await _store.upsertClient(updated);
    notifyListeners();
  }

  Future<void> deleteClient(String id) async {
    final removedIds =
        debtTransactions.where((t) => t.clientId == id).map((t) => t.id).toList();
    clients.removeWhere((c) => c.id == id);
    debtTransactions.removeWhere((t) => t.clientId == id);
    await _store.deleteClient(id);
    notifyListeners();
    for (final debtId in removedIds) {
      unawaited(_reminders?.cancel(debtId) ?? Future<void>.value());
    }
  }

  Future<void> addDebtTransaction(DebtTransaction transaction) async {
    debtTransactions.insert(0, transaction);
    await _store.upsertDebtTransaction(transaction);
    notifyListeners();
    _scheduleReminder(transaction);
  }

  /// [clearDueDate] = true بيمسح تاريخ الاستحقاق (لأن null في [dueDate]
  /// معناها "سيب القيمة القديمة" زي باقي الحقول).
  Future<void> updateDebtTransaction(
    String id, {
    double? amount,
    String? note,
    DateTime? dueDate,
    bool clearDueDate = false,
    bool? delivered,
  }) async {
    final index = debtTransactions.indexWhere((t) => t.id == id);
    if (index == -1) return;
    final current = debtTransactions[index];
    final updated = DebtTransaction(
      id: current.id,
      clientId: current.clientId,
      direction: current.direction,
      amount: amount ?? current.amount,
      note: note ?? current.note,
      timestamp: current.timestamp,
      dueDate: clearDueDate ? null : (dueDate ?? current.dueDate),
      delivered: delivered ?? current.delivered,
    );
    debtTransactions[index] = updated;
    await _store.upsertDebtTransaction(updated);
    notifyListeners();
    _scheduleReminder(updated); // بيلغي القديم دايمًا، ويجدول الجديد لو فيه dueDate
  }

  /// تبديل حالة "تم التسليم" لدين معيّن - مع تأكيد المستخدم (الحوار
  /// نفسه في الواجهة)، مش هنا. دالة مباشرة بسيطة للاستدعاء من الواجهة.
  Future<void> toggleDebtDelivered(String id) async {
    final current = debtTransactions.where((t) => t.id == id).firstOrNull;
    if (current == null) return;
    await updateDebtTransaction(id, delivered: !current.delivered);
  }

  Future<void> deleteDebtTransaction(String id) async {
    debtTransactions.removeWhere((t) => t.id == id);
    await _store.deleteDebtTransaction(id);
    notifyListeners();
    unawaited(_reminders?.cancel(id) ?? Future<void>.value());
  }

  void _scheduleReminder(DebtTransaction t) {
    final scheduler = _reminders;
    if (scheduler == null) return;
    final name = clients.where((c) => c.id == t.clientId).map((c) => c.name).firstOrNull ?? '';
    unawaited(scheduler.schedule(t, clientName: name));
  }

  /// كام أنا مديون للعميل ده (0 لو مفيش دين عليّ).
  double owedByMeTo(String clientId) {
    final net = clientNet(clientId);
    return net < 0 ? -net : 0;
  }

  /// سداد دين العميل (أنا مديون له) من محفظة: بنسجّل سحب يدوي من المحفظة
  /// + معاملة سداد (مبلغ سالب في weOweThem، فـ moneyIOwe بينقص بنفس
  /// المبلغ وصافي الثروة مبيتغيرش). لو تسجيل الدين فشل بعد السحب، بنلغي
  /// السحب عشان ما يفضلش رصيد المحفظة ناقص من غير سداد مسجّل.
  Future<void> payDebtFromWallet({
    required String clientId,
    required String walletId,
    required double amount,
  }) async {
    if (amount <= 0 || amount.isNaN || amount.isInfinite) {
      throw ArgumentError('المبلغ يجب أن يكون موجبًا وصالحًا: $amount');
    }
    final client = clients.where((c) => c.id == clientId).firstOrNull;
    final wallet = wallets.where((w) => w.id == walletId && !w.archived).firstOrNull;
    if (client == null) throw ArgumentError('عميل غير موجود');
    if (wallet == null) throw ArgumentError('محفظة غير موجودة أو مؤرشفة');
    if (amount > owedByMeTo(clientId) + 0.005) {
      throw ArgumentError('المبلغ أكبر من الدين المسجّل');
    }

    final withdrawal = await recordManualTransaction(
      walletId: walletId,
      type: FinancialEventType.withdrawal,
      amount: amount,
      note: 'سداد دين لـ ${client.name}',
    );
    try {
      await addDebtTransaction(DebtTransaction(
        id: generateDebtId(),
        clientId: clientId,
        direction: DebtEntryDirection.weOweThem,
        amount: -amount,
        timestamp: DateTime.now(),
        note: 'سداد من ${wallet.name}',
      ));
    } catch (_) {
      await deleteEvent(withdrawal.id);
      rethrow;
    }
  }

  /// كل الأحداث اللي لسه محتاجة مراجعتك (ثقة أقل من صندوق المراجعة) -
  /// دي جوهر "Inbox" - أي حدث جديد بيتصنف تلقائي لـ Auto Apply (ثقة
  /// عالية، بيأثر على الرصيد على طول) أو Review (هنا، محتاج تأكيدك).
  List<FinancialEvent> get pendingReview => events.where((e) => e.confidence < 85).toList();

  /// الأحداث اللي اتطبقت فعلًا (Auto Apply) - ظهرت في الأرصدة من غير
  /// ما تحتاج مراجعة
  List<FinancialEvent> get autoAppliedEvents => events.where((e) => e.confidence >= 85).toList();

  // ---------------------------------------------------------------------
  // Pocket - يدوي بالكامل، الرصيد = مجموع كل التعديلات (بيدينا History مجانًا)
  // ---------------------------------------------------------------------

  Future<void> addPocketAdjustment(double delta, {String? note}) async {
    final id = generateEventId();
    await _store.addPocketAdjustment(id, delta, note);
    pocketHistory.insert(
      0,
      PocketAdjustmentRow(
        id: id,
        delta: delta,
        note: note,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    pocketBalance += delta;
    notifyListeners();
  }

  Future<void> setPocketBalanceAbsolute(double value) async {
    final delta = value - pocketBalance;
    if (delta == 0) return;
    await addPocketAdjustment(delta, note: 'ضبط يدوي للرصيد');
  }

  // ---------------------------------------------------------------------
  // معاملة يدوية عادية (إيداع/سحب) — منفصلة تمامًا عن "تصحيح الرصيد"
  // ---------------------------------------------------------------------

  /// بتسجّل إيداع/سحب كعملية عادية في الـ timeline (بتأثر على الرصيد
  /// بالـ delta بس، من غير ما تفرض رصيد مطلق زي setWalletBalanceManually).
  Future<FinancialEvent> recordManualTransaction({
    required String walletId,
    required FinancialEventType type,
    required double amount,
    String? note,
  }) async {
    if (type != FinancialEventType.deposit && type != FinancialEventType.withdrawal) {
      throw ArgumentError('النوع لازم يكون إيداع أو سحب بس: $type');
    }
    if (amount <= 0 || amount.isNaN || amount.isInfinite) {
      throw ArgumentError('المبلغ يجب أن يكون موجبًا وصالحًا: $amount');
    }
    final event = FinancialEvent(
      id: generateEventId(),
      source: FinancialSource.manual,
      eventType: type,
      amount: amount,
      timestamp: DateTime.now(),
      confidence: 100,
      rawMessage: note ?? '',
      rawSource: 'manual_entry',
      walletId: walletId,
      metadata: const {'manual': true},
    );
    await ingest(event);
    return event;
  }

  // ---------------------------------------------------------------------
  // Undo — آخر [undoWindow] معاملات
  // ---------------------------------------------------------------------

  /// آخر معاملات (الأحدث أولًا) اللي ينفع نتراجع عنها.
  List<FinancialEvent> get undoableEvents => List.unmodifiable(events.take(undoWindow));

  bool canUndo(String eventId) => undoableEvents.any((e) => e.id == eventId);

  bool get canRestoreUndone => _recentlyDeleted.isNotEmpty;

  /// بتحذف المعاملة (والتحويل الداخلي بزوجه كامل، عشان ما يفضلش نص
  /// تحويل يبوّظ الأرصدة) وبتحتفظ بيها لاستعادة سريعة. false لو المعاملة
  /// مش ضمن آخر [undoWindow].
  Future<bool> undoEvent(String eventId) async {
    if (!canUndo(eventId)) return false;
    final event = events.firstWhere((e) => e.id == eventId);
    final group = <FinancialEvent>[event];
    if (isWalletTransferEvent(event) && event.linkedEventId != null) {
      final linked = events.where((e) => e.id == event.linkedEventId).firstOrNull;
      if (linked != null) group.add(linked);
    }

    _recentlyDeleted.add(group);
    if (_recentlyDeleted.length > undoWindow) _recentlyDeleted.removeAt(0);

    if (group.length == 2) {
      await deleteTransferPair(event.id);
    } else {
      await deleteEvent(event.id);
    }
    return true;
  }

  /// استعادة آخر معاملة اتراجع عنها (زر "إعادة" في الـ SnackBar).
  Future<bool> restoreLastUndone() async {
    if (_recentlyDeleted.isEmpty) return false;
    final group = _recentlyDeleted.removeLast();
    if (group.length == 2) {
      await _store.saveEventPair(group[0], group[1]);
    } else {
      await _store.upsertEvent(group[0]);
    }
    for (final e in group) {
      events.insert(_insertIndexFor(e), e);
    }
    _recomputeWallets();
    notifyListeners();
    return true;
  }

  /// القايمة بترتيب الأحدث أولًا — بنحط الحدث المستعاد في مكانه الزمني.
  int _insertIndexFor(FinancialEvent e) {
    final i = events.indexWhere((x) => !x.timestamp.isAfter(e.timestamp));
    return i == -1 ? events.length : i;
  }

  // ---------------------------------------------------------------------
  // تعديل يدوي (على معاملة واحدة، أو رصيد محفظة كامل) + التقاط التعلم
  // ---------------------------------------------------------------------

  Future<void> updateEventManually(
    String id, {
    double? amount,
    double? balanceAfter,
    FinancialEventType? eventType,
  }) async {
    final index = events.indexWhere((e) => e.id == id);
    if (index == -1) return;
    final original = events[index];

    final updated = original.copyWith(
      amount: amount,
      balanceAfter: balanceAfter,
      eventType: eventType,
      confidence: 99,
      metadata: {...original.metadata, 'manuallyEdited': true},
    );
    events[index] = updated;
    await _store.upsertEvent(updated);

    // لو المستخدم حدد نوع عملية واضح لحدث كان غامض، نتعلم من الرسالة
    // دي عشان أي رسالة شبهها بعد كده تتصنف صح من غير ما نسأل تاني
    if (eventType != null &&
        eventType != FinancialEventType.unknown &&
        original.eventType != eventType) {
      final fingerprint = MessageFingerprint.of(original.rawMessage);
      _learningMemory[fingerprint] = eventType;
      await _store.saveLearningCorrection(fingerprint, eventType);
    }

    _recomputeWallets();
    notifyListeners();
  }

  Future<void> confirmEvent(String id) async {
    final index = events.indexWhere((e) => e.id == id);
    if (index == -1) return;
    final updated = events[index].copyWith(
      confidence: 99,
      metadata: {...events[index].metadata, 'userConfirmed': true},
    );
    events[index] = updated;
    await _store.upsertEvent(updated);
    _recomputeWallets();
    notifyListeners();
  }

  Future<void> deleteEvent(String id) async {
    events.removeWhere((e) => e.id == id);
    await _store.deleteEvent(id);
    _recomputeWallets();
    notifyListeners();
  }

  /// I1: تعديل رصيد محفظة بـ walletId (بدل FinancialSource)
  Future<void> setWalletBalanceManually(String walletId, double value) async {
    // نحدد الـ legacySource المقابل للـ walletId (للتوافق مع _tryReconcile الحالي)
    final FinancialSource legacySource;
    if (walletId == kLegacyWalletIdVf) {
      legacySource = FinancialSource.vodafoneCash;
    } else if (walletId == kLegacyWalletIdNbe) {
      legacySource = FinancialSource.alAhlyBank;
    } else {
      // محفظة مخصصة — نستخدم manual كـ source
      legacySource = FinancialSource.manual;
    }
    await ingest(
      FinancialEvent(
        id: generateEventId(),
        source: legacySource,
        eventType: FinancialEventType.manualAdjustment,
        balanceAfter: value,
        confidence: 99,
        timestamp: DateTime.now(),
        rawMessage: 'تعديل يدوي للرصيد',
        rawSource: 'manual',
        walletId: walletId,
      ),
    );
  }

  List<MapEntry<String, int>> get recurringPersons {
    final counts = <String, int>{};
    for (final e in events) {
      final p = e.person?.trim();
      if (p == null || p.isEmpty) continue;
      counts[p] = (counts[p] ?? 0) + 1;
    }
    final entries = counts.entries.where((e) => e.value >= 2).toList();
    entries.sort((a, b) => b.value.compareTo(a.value));
    return entries;
  }

  double? lastAmountForPerson(String person) {
    for (final e in events) {
      if (e.person == person && e.amount != null) return e.amount;
    }
    return null;
  }

  /// I1: آخر حدث لمحفظة معينة بـ walletId
  FinancialEvent? lastEventForWallet(String walletId) {
    for (final e in events) {
      if (e.walletId == walletId) return e;
      // Backward compat للأحداث القديمة
      if (e.walletId == null) {
        final mapped = legacySourceToWalletId(e.source);
        if (mapped == walletId) return e;
      }
    }
    return null;
  }

  // -----------------------------------------------------------------------
  // I1: إدارة المحافظ والمصادر
  // -----------------------------------------------------------------------

  Future<void> addWallet(Wallet wallet) async {
    wallets.insert(0, wallet);
    await _store.upsertWallet(wallet);
    notifyListeners();
  }

  Future<void> updateWallet(Wallet wallet) async {
    final idx = wallets.indexWhere((w) => w.id == wallet.id);
    if (idx == -1) return;
    wallets[idx] = wallet;
    await _store.upsertWallet(wallet);
    notifyListeners();
  }

  /// Archive بدل Delete — الأحداث تبقى، المحفظة تختفي من الـ UI الرئيسي
  Future<void> archiveWallet(String walletId) async {
    final idx = wallets.indexWhere((w) => w.id == walletId);
    if (idx == -1) return;
    final archived = wallets[idx].copyWith(archived: true);
    wallets[idx] = archived;
    await _store.upsertWallet(archived);
    notifyListeners();
  }

  /// إلغاء الأرشفة — ترجيع المحفظة للقائمة الرئيسية
  Future<void> unarchiveWallet(String walletId) async {
    final idx = wallets.indexWhere((w) => w.id == walletId);
    if (idx == -1) return;
    final unarchived = wallets[idx].copyWith(archived: false);
    wallets[idx] = unarchived;
    await _store.upsertWallet(unarchived);
    notifyListeners();
  }

  /// حذف نهائي — للمحافظ المؤرشفة بس (خطوة أمان: لازم أرشفة الأول).
  /// بيمسح كل أحداث المحفظة ومصادرها (غير كده رسايل SMS الجاية كانت
  /// هتفضل تتربط بمحفظة مش موجودة).
  Future<void> deleteWallet(String walletId) async {
    final wallet = wallets.where((w) => w.id == walletId).firstOrNull;
    if (wallet != null && !wallet.archived) {
      throw ArgumentError('لازم تؤرشف المحفظة الأول قبل الحذف النهائي');
    }

    final eventIds = eventsForWallet(walletId).map((e) => e.id).toSet();
    final sourceIds = sourcesForWallet(walletId).map((s) => s.id).toList();

    // كتابة واحدة لكل الأحداث بدل حذف كل حدث لوحده (كل حذف كان بيعيد
    // قراءة وكتابة كل القايمة).
    await _store.deleteEvents(eventIds);
    for (final id in sourceIds) {
      await _store.deleteWalletSource(id);
    }
    await _store.deleteWallet(walletId);
    await _store.addDeletedWalletId(walletId);

    events.removeWhere((e) => eventIds.contains(e.id));
    walletSources.removeWhere((s) => s.walletId == walletId);
    wallets.removeWhere((w) => w.id == walletId);
    _deletedWalletIds = {..._deletedWalletIds, walletId};
    _recentlyDeleted.removeWhere((g) => g.any((e) => eventIds.contains(e.id)));

    _recomputeWallets();
    notifyListeners();
  }

  Future<void> addWalletSource(WalletSource source) async {
    walletSources.add(source);
    await _store.upsertWalletSource(source);
    notifyListeners();
  }

  Future<void> updateWalletSource(WalletSource source) async {
    final idx = walletSources.indexWhere((s) => s.id == source.id);
    if (idx == -1) return;
    walletSources[idx] = source;
    await _store.upsertWalletSource(source);
    notifyListeners();
  }

  Future<void> removeWalletSource(String id) async {
    walletSources.removeWhere((s) => s.id == id);
    await _store.deleteWalletSource(id);
    notifyListeners();
  }

  /// الأحداث المرتبطة بمحفظة معينة
  List<FinancialEvent> eventsForWallet(String walletId) {
    return events.where((e) {
      if (e.walletId == walletId) return true;
      if (e.walletId == null) {
        return legacySourceToWalletId(e.source) == walletId;
      }
      return false;
    }).toList();
  }

  /// المصادر المرتبطة بمحفظة معينة
  List<WalletSource> sourcesForWallet(String walletId) =>
      walletSources.where((s) => s.walletId == walletId).toList();

  /// هل هذا الـ identifier مستخدم بالفعل بمحفظة أخرى؟ (لمنع التعارض)
  WalletSource? findConflictingSource(String identifier, String excludeWalletId) {
    for (final s in walletSources) {
      if (s.walletId == excludeWalletId) continue;
      if (s.identifier.toLowerCase() == identifier.toLowerCase()) return s;
    }
    return null;
  }
  // -----------------------------------------------------------------------
  // I4: إحصائيات الدخل/المصروف — walletTransfer لا يدخل في أي منهما
  // -----------------------------------------------------------------------

  bool _isIncomeType(FinancialEventType t) => isIncomingEventType(t);
  bool _isExpenseType(FinancialEventType t) => isOutgoingEventType(t);
  // walletTransferOut/In excluded from both ^ automatically

  double totalIncomeForMonth(DateTime month) {
    final start = DateTime(month.year, month.month, 1);
    final end = DateTime(month.year, month.month + 1, 1);
    return events
        .where((e) =>
            e.confidence >= 85 &&
            _isIncomeType(e.eventType) &&
            e.timestamp.isAfter(start.subtract(const Duration(milliseconds: 1))) &&
            e.timestamp.isBefore(end) &&
            e.amount != null)
        .fold(0.0, (s, e) => s + e.amount!);
  }

  double totalExpenseForMonth(DateTime month) {
    final start = DateTime(month.year, month.month, 1);
    final end = DateTime(month.year, month.month + 1, 1);
    return events
        .where((e) =>
            e.confidence >= 85 &&
            _isExpenseType(e.eventType) &&
            e.timestamp.isAfter(start.subtract(const Duration(milliseconds: 1))) &&
            e.timestamp.isBefore(end) &&
            e.amount != null)
        .fold(0.0, (s, e) => s + e.amount!);
  }
  // -----------------------------------------------------------------------
  // I4: التحويل الداخلي بين المحافظ
  // -----------------------------------------------------------------------

  /// ينشئ زوج أحداث مترابطين (atomic — SharedPreferences write واحد).
  ///
  /// القيود المفروضة:
  ///   - fromWalletId != toWalletId
  ///   - amount > 0
  Future<void> transferBetweenWallets({
    required String fromWalletId,
    required String toWalletId,
    required double amount,
    String? note,
  }) async {
    if (fromWalletId == toWalletId) {
      throw ArgumentError('from == to: لا يمكن التحويل لنفس المحفظة');
    }
    if (amount <= 0 || amount.isNaN || amount.isInfinite) {
      throw ArgumentError('المبلغ يجب أن يكون موجبًا وصالحًا: $amount');
    }

    final now = DateTime.now();
    final outId = generateEventId();
    final inId  = generateEventId();

    final outEvent = FinancialEvent(
      id: outId,
      source: FinancialSource.manual,
      eventType: FinancialEventType.walletTransferOut,
      amount: amount,
      timestamp: now,
      confidence: 99,
      rawMessage: note ?? 'تحويل داخلي',
      rawSource: 'manual_transfer',
      walletId: fromWalletId,
      linkedEventId: inId,
    );

    final inEvent = FinancialEvent(
      id: inId,
      source: FinancialSource.manual,
      eventType: FinancialEventType.walletTransferIn,
      amount: amount,
      timestamp: now,
      confidence: 99,
      rawMessage: note ?? 'تحويل داخلي',
      rawSource: 'manual_transfer',
      walletId: toWalletId,
      linkedEventId: outId,
    );

    // Atomic: load → add both → save في write واحد
    await _store.saveEventPair(outEvent, inEvent);

    // تحديث الـ in-memory list
    events.insertAll(0, [outEvent, inEvent]);
    _recomputeWallets();
    notifyListeners();
  }

  /// حذف زوج التحويل بالكامل (atomic).
  Future<void> deleteTransferPair(String eventId) async {
    final event = events.where((e) => e.id == eventId).firstOrNull;
    if (event == null) return;
    final linkedId = event.linkedEventId;

    if (linkedId != null) {
      await _store.deleteEventPair(eventId, linkedId);
      events.removeWhere((e) => e.id == eventId || e.id == linkedId);
    } else {
      // حدث منفرد (عادةً لن يحدث) — احذفه بشكل عادي
      await _store.deleteEvent(eventId);
      events.removeWhere((e) => e.id == eventId);
    }
    _recomputeWallets();
    notifyListeners();
  }

  /// تعديل مبلغ التحويل الداخلي — يحدّث الزوج بأكمله (atomic).
  Future<void> editTransferAmount(String eventId, double newAmount) async {
    if (newAmount <= 0 || newAmount.isNaN || newAmount.isInfinite) {
      throw ArgumentError('المبلغ يجب أن يكون موجبًا: $newAmount');
    }

    final event = events.where((e) => e.id == eventId).firstOrNull;
    if (event == null) return;
    final linkedId = event.linkedEventId;
    if (linkedId == null) return;

    final linked = events.where((e) => e.id == linkedId).firstOrNull;
    if (linked == null) return;

    final updatedA = event.copyWith(amount: newAmount);
    final updatedB = linked.copyWith(amount: newAmount);

    await _store.saveEventPair(updatedA, updatedB);

    final iA = events.indexWhere((e) => e.id == eventId);
    final iB = events.indexWhere((e) => e.id == linkedId);
    if (iA >= 0) events[iA] = updatedA;
    if (iB >= 0) events[iB] = updatedB;

    _recomputeWallets();
    notifyListeners();
  }

  /// هل الحدث جزء من تحويل داخلي؟
  bool isWalletTransferEvent(FinancialEvent e) =>
      e.eventType == FinancialEventType.walletTransferOut ||
      e.eventType == FinancialEventType.walletTransferIn;
}
