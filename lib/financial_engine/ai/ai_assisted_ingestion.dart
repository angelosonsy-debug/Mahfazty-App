import 'dart:async';

import '../parser/sms_parser.dart';
import '../parser/transaction_candidate_filter.dart';
import '../parser/message_reassembler.dart';
import '../parser/notification_parser.dart';
import '../policy/source_policy.dart';
import '../engine/financial_engine.dart';
import '../models/financial_event.dart';
import '../models/wallet_source.dart';
import '../../core/utils/text_normalizer.dart';
import '../../core/services/rejection_log.dart';

/// طبقة تنسيق مستقلة: Rule Engine (Templates + SemanticClassifier) بس.
///
/// فيتشر "الفهم الذكي" عبر AI backend خارجي اتشال بالكامل من المشروع
/// (كان هنا AiBackendClient/AiSettingsStore) - قرار واعي لحد ما السيرفر
/// بتاعه يتعمله deploy فعليًا. التطبيق offline-first بطبيعته، فمفيش أي
/// تأثير على الاستقبال العادي - كل رسالة بتتحلل بمنطق القواعد الداخلي
/// بس (Templates للمصادر الجاهزة، SemanticClassifier لأي مصدر ديناميكي
/// المستخدم ضافه بنفسه)، ولو فشل الاستخراج، بتروح لصندوق المراجعة بدل
/// ما تضيع (راجع R-fix7/R-fix4 تحت).
///
/// قرار "مين المصدر المقبول؟" قاعدة صلبة بتتطبق قبل أي حاجة تانية. المصدر
/// مقبول في حالتين: (أ) أحد المصدرين الثابتين الجاهزين (SourcePolicy —
/// فودافون كاش/البنك الأهلي، وليهم Templates حرفية جاهزة) أو (ب) مصدر
/// مُسجّل ديناميكيًا من المستخدم نفسه (WalletSource من نوع SMS على أي
/// محفظة — بنك مصر، أورنج كاش، اتصالات كاش، وي باي، ...) وفي الحالة دي
/// مفيش Template جاهز، فالتفسير بيعتمد على SemanticClassifier (كلمات
/// مفتاحية + "بمبلغ") مباشرة، ونفس درجات الثقة المتدرجة اللي بتتطبق على
/// أي رسالة من مصدر ثابت مطابقتش Template بالحرف.
class AiAssistedIngestion {
  final FinancialEngine engine;

  /// المثيل الوحيد للـ Reassembler — المسار الكامل:
  /// Raw SMS/Notification → MessageReassembler → SourcePolicy → RuleEngine → engine.ingest
  final MessageReassembler _reassembler = MessageReassembler();
  Timer? _fragmentFlushTimer;
  bool _flushingFragments = false;

  AiAssistedIngestion(this.engine);

  Future<void> ingestSms(String sender, String body, {DateTime? receivedAt}) async {
    final source = SourcePolicy.identifySmsSource(sender);

    // مش معروف ثابتًا؟ نشوف لو المستخدم نفسه سجّل المرسل ده كـ WalletSource
    // من محفظة (فودافون/الأهلي بس عندهم Templates جاهزة، أي بنك/محفظة
    // تانية المستخدم ضافها بنفسه بتعدّي من هنا). البوابة لسه صلبة — لو
    // مش معروف ثابتًا ومش مسجّل يدويًا، نرفض فورًا.
    final isDynamic = source == SmsSourceMatch.unknown && _hasDynamicSmsSource(sender);
    if (source == SmsSourceMatch.unknown && !isDynamic) {
      // R-fix2: قبل كده كان بيترفض من غير أي أثر - لو رسالة بنك حقيقية
      // اترفضت بسبب اختلاف بسيط في اسم المرسل، مفيش طريقة للمستخدم
      // يكتشف ده. بنسجّله هنا بس عشان التشخيص (مش event مالي).
      unawaited(RejectionLog.log(
        source: 'sms',
        identifier: sender,
        reason: 'المرسل غير معروف (مش مطابق لأي بنك/محفظة مسجّلة)',
        snippet: body,
      ));
      return;
    }

    final normalized = TextNormalizer.prepare(body);

    // C1 — Fragmentation Reassembly: مش بنبعت fragment ناقص للـ parser.
    // بنعدي الرسالة على الـ reassembler الأول. لو رجع قائمة فاضية، الـ
    // fragment اتخزن وهنستنى الجزء القادم. لو رجع رسالة/رسائل مكتملة،
    // كل واحدة منهم بتعدي على المسار الكامل (Rule Engine → engine.ingest).
    final assembled = _reassembler.addSmsFragment(
      sender: sender,
      normalizedBody: normalized,
      receivedAt: receivedAt ?? DateTime.now(),
    );
    for (final msg in assembled) {
      await _processSmsMessage(
        sender: sender,
        normalizedBody: msg.text,
        source: source,
        isDynamicSource: isDynamic,
        receivedAt: msg.timestamp,
      );
    }
    _ensureFragmentFlushTimer();
  }

  void _ensureFragmentFlushTimer() {
    if (!_reassembler.hasPendingFragments || _fragmentFlushTimer?.isActive == true) return;
    // يفحص كل ثانية بدل الاعتماد على وصول SMS أخرى؛ الرسالة الجزئية
    // الوحيدة تُرسل للمراجعة بعد انتهاء نافذة التجميع حتى لو لم تصل رسالة ثانية.
    _fragmentFlushTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      if (_flushingFragments) return;
      _flushingFragments = true;
      try {
        final expired = _reassembler.flushExpired();
        for (final msg in expired) {
          final matchedSource = SourcePolicy.identifySmsSource(msg.sender);
          final dynamicSource = matchedSource == SmsSourceMatch.unknown &&
              _hasDynamicSmsSource(msg.sender);
          if (matchedSource == SmsSourceMatch.unknown && !dynamicSource) {
            unawaited(RejectionLog.log(
              source: 'sms',
              identifier: msg.sender,
              reason: 'المرسل غير معروف (بعد انتهاء نافذة تجميع الأجزاء)',
              snippet: msg.text,
            ));
            continue;
          }
          await _processSmsMessage(
            sender: msg.sender,
            normalizedBody: msg.text,
            source: matchedSource,
            isDynamicSource: dynamicSource,
            receivedAt: msg.timestamp,
          );
        }
        if (!_reassembler.hasPendingFragments) timer.cancel();
      } finally {
        _flushingFragments = false;
      }
    });
  }

  /// فيه WalletSource من نوع SMS، مفعّلة، ومعرّفها بيطابق المرسل ده؟
  /// نفس منطق المطابقة المستخدم في [_assignWalletId] (substring في
  /// الاتجاهين) عشان القرارين يفضلوا متسقين مع بعض.
  bool _hasDynamicSmsSource(String sender) {
    final lower = sender.toLowerCase();
    return engine.walletSources.any((ws) {
      if (!ws.enabled || ws.sourceType != SourceType.sms) return false;
      final id = ws.identifier.toLowerCase();
      return lower.contains(id) || id.contains(lower);
    });
  }

  Future<void> _processSmsMessage({
    required String sender,
    required String normalizedBody,
    required SmsSourceMatch source,
    required bool isDynamicSource,
    required DateTime receivedAt,
  }) async {
    // I6 — Candidate Filter: AFTER reassembly, BEFORE parser
    final candidate = TransactionCandidateFilter.check(sender, normalizedBody);
    if (candidate.status == CandidateStatus.nonFinancial) {
      // R-fix3: رسالة OTP أو تنبيه أمني أو معلوماتية غالبًا — بس لو
      // رسالة مالية حقيقية جت بصياغة قريبة من الأنماط دي غلطًا، قبل
      // كده كانت بتتفقد من غير أي أثر. بنسجّلها للتشخيص بس (مش event).
      unawaited(RejectionLog.log(
        source: 'sms',
        identifier: sender,
        reason: 'اتصنّفت كرسالة غير مالية (OTP/تنبيه أمني/معلوماتي)',
        snippet: normalizedBody,
      ));
      return; // رسالة OTP أو تنبيه أمني أو معلوماتية — نتجاهلها تمامًا
    }
    if (candidate.status == CandidateStatus.uncertain) {
      // نروّح للـ Review مباشرة بدون parser — لا ننشئ event غلط
      final uncertainEvent = FinancialEvent(
        id: generateEventId(),
        source: SourcePolicy.legacyFinancialSourceFor(source),
        eventType: FinancialEventType.unknown,
        amount: null,
        confidence: 20, // أقل من 85 → تروح للـ Review
        timestamp: receivedAt,
        rawMessage: normalizedBody,
        rawSource: sender,
      );
      await engine.ingest(_assignWalletId(uncertainEvent, sender));
      return;
    }
    // candidate.status == financial → المسار الطبيعي عبر Rule Engine
    final ruleResult = SmsParser.parse(
      sender,
      normalizedBody,
      receivedAt: receivedAt,
      isDynamicallyRegistered: isDynamicSource,
    );
    final ruleEvent = ruleResult.event;

    // استخراج ناجح (ثقة عالية أو واطية) → ingest زي ما هو (قد يروح
    // للـ Review لو الثقة أقل من 85، مش هنا شأننا نفرّق).
    if (ruleEvent != null) {
      await engine.ingest(_assignWalletId(ruleEvent, sender));
      return;
    }

    // R-fix7: قبل كده لو مفيش rule result، الحدث كان بيضيع تمامًا من
    // غير أي أثر - رغم إن candidate.status == financial هنا (يعني
    // الفلتر واثق إنها معاملة حقيقية!). ده كان متناقض مع حالة uncertain
    // فوق اللي بتتحمي بالمراجعة رغم ثقة أقل. نفس الحماية هنا: نسجّلها
    // بثقة منخفضة في صندوق المراجعة بدل ما تضيع، والمستخدم يأكّدها يدويًا.
    unawaited(RejectionLog.log(
      source: 'sms',
      identifier: sender,
      reason: 'اتأكد إنها مالية لكن فشل الباحث الداخلي في استخراج التفاصيل',
      snippet: normalizedBody,
    ));
    final fallbackEvent = FinancialEvent(
      id: generateEventId(),
      source: SourcePolicy.legacyFinancialSourceFor(source),
      eventType: FinancialEventType.unknown,
      amount: null,
      confidence: 20,
      timestamp: receivedAt,
      rawMessage: normalizedBody,
      rawSource: sender,
    );
    await engine.ingest(_assignWalletId(fallbackEvent, sender));
  }

  Future<void> ingestNotification(
    String packageName,
    String title,
    String text, {
    DateTime? receivedAt,
  }) async {
    if (!SourcePolicy.isInstaPayAppNotification(packageName)) return;

    final normalized = TextNormalizer.prepare('$title $text');

    // C1 — نفس منطق الـ reassembly للإشعارات
    final assembled = _reassembler.addNotificationFragment(
      packageName: packageName,
      normalizedCombinedText: normalized,
      receivedAt: receivedAt ?? DateTime.now(),
    );
    for (final msg in assembled) {
      await _processNotificationMessage(
        packageName: packageName,
        title: title,
        normalizedText: msg.text,
        receivedAt: msg.timestamp,
      );
    }
  }

  Future<void> _processNotificationMessage({
    required String packageName,
    required String title,
    required String normalizedText,
    required DateTime receivedAt,
  }) async {
    final ruleEvent = NotificationParser.analyze(
      packageName, title, normalizedText, receivedAt: receivedAt);

    if (ruleEvent != null) {
      await engine.ingest(_assignWalletId(ruleEvent, packageName));
      return;
    }

    // R-fix4: قبل كده لو NotificationParser رجّع null، الإشعار كان بيتفقد
    // تمامًا من غير أي أثر - عكس مسار الـ SMS اللي عنده حماية "uncertain
    // → مراجعة" من الأول. نضيف نفس الحماية هنا: نسجّله بثقة منخفضة في
    // صندوق المراجعة بدل ما يضيع، عشان المستخدم على الأقل يشوفه ويأكّده
    // يدويًا.
    await engine.ingest(_assignWalletId(
      FinancialEvent(
        id: generateEventId(),
        source: FinancialSource.instaPay,
        eventType: FinancialEventType.unknown,
        amount: null,
        confidence: 20,
        timestamp: receivedAt,
        rawMessage: '$title $normalizedText'.trim(),
        rawSource: packageName,
      ),
      packageName,
    ));
  }

  /// I1: يحدد walletId المناسب للـ event بناءً على المصدر الفعلي + ربط المستخدم.
  FinancialEvent _assignWalletId(FinancialEvent event, String rawIdentifier) {
    if (event.walletId != null) return event;

    try {
      final ws = engine.walletSources.firstWhere(
        (ws) {
          if (!ws.enabled) return false;
          final lower = rawIdentifier.toLowerCase();
          final id = ws.identifier.toLowerCase();
          return lower.contains(id) || id.contains(lower);
        },
      );
      return FinancialEvent(
        id: event.id,
        source: event.source,
        eventType: event.eventType,
        amount: event.amount,
        currency: event.currency,
        balanceAfter: event.balanceAfter,
        merchant: event.merchant,
        person: event.person,
        reference: event.reference,
        timestamp: event.timestamp,
        confidence: event.confidence,
        rawMessage: event.rawMessage,
        rawSource: event.rawSource,
        metadata: event.metadata,
        category: event.category,
        walletId: ws.walletId,
        linkedEventId: event.linkedEventId,
      );
    } catch (_) {
      return event;
    }
  }
}
