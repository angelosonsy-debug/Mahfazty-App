# Data Safety — إجابات Google Play Console

> هذا الملف يحتوي إجابات مستخلصة من الكود الفعلي (مش تخمين).
> مصدر كل إجابة موضح بجانبها.

---

## هل التطبيق يجمع بيانات مستخدم؟ → نعم

---

## البيانات المجمَّعة

### 1. رسائل SMS
- **ما يُجمَّع:** محتوى رسائل SMS من مرسلين محددين يختارهم المستخدم.
- **المصدر:** `SmsReceiver.kt` + `AiAssistedIngestion.ingestSms()`
- **هل تُشارَك؟** لا — فيتشر "الفهم الذكي" (Anthropic) اتشال بالكامل من
  التطبيق حاليًا، التحليل كله محلي (Rule Engine) من غير أي اتصال خارجي.
- **هل مشفرة أثناء الإرسال؟** لا تُرسَل أصلًا (لا يوجد اتصال خارجي)
- **هل يمكن للمستخدم حذفها؟** نعم (حذف التطبيق أو مسح البيانات)
- **لماذا تُجمَّع؟** استخراج بيانات المعاملات المالية تلقائيًا (core functionality)
- **Data Safety category:** Messages → SMS or MMS

### 2. إشعارات التطبيقات
- **ما يُجمَّع:** محتوى إشعارات تطبيقات الدفع المحددة.
- **المصدر:** `MahfaztyNotificationListener.kt`
- **هل تُشارَك؟** لا (راجع ملحوظة فيتشر "الفهم الذكي" في #1 فوق)
- **Data Safety category:** Messages → In-app messages (أو Other in-app messages)

### 3. البيانات المالية
- **ما يُجمَّع:** مبالغ المعاملات، أرصدة المحافظ، أنواع المعاملات.
- **المصدر:** `LocalStore.dart` → SharedPreferences
- **هل تُشارَك؟** لا — محلية فقط على جهاز المستخدم.
- **Data Safety category:** Financial info → Other financial info

### 4. النسخ الاحتياطي (يدوي — نسخ/لصق، بدون أي خدمة خارجية)
- **ما يُجمَّع:** نفس بيانات #3 (معاملات، أرصدة، محافظ) في ملف JSON واحد،
  يظهر للمستخدم نفسه كنص يقدر ينسخه أو يلصقه بمكان من اختياره.
- **المصدر:** `BackupService.exportBackup()` / `importBackup()`
- **أين يُخزَّن؟** مفيش أي تخزين أو نقل عبر التطبيق نفسه — التطبيق بيعرض
  النص للمستخدم بس (عبر Clipboard)، وهو اللي بيقرر يحفظه فين (ملاحظة،
  إيميل لنفسه، إلخ). التطبيق مالوش أي اتصال بأي سيرفر أو خدمة سحابية في
  هذه الخطوة.
- **ملحوظة تاريخية:** كان فيه نسخ احتياطي سحابي اختياري عبر تسجيل دخول
  بـ Google Drive (`appDataFolder`)، اتشال بالكامل من المشروع حاليًا —
  محدش بيستخدم Google Sign-In ولا Drive API في النسخة دي من التطبيق.
- **Data Safety category:** Financial info → Other financial info (نفس
  تصنيف #3 — الموقع برضه على جهاز المستخدم/في حافظة النسخ بتاعته)

---

## البيانات التي لا تُجمَّع

| البيانات | السبب |
|---------|------|
| الموقع الجغرافي | لا يوجد `ACCESS_FINE_LOCATION` في Manifest |
| جهات الاتصال | لا يوجد `READ_CONTACTS` |
| معرّفات الجهاز (IMEI) | لا يوجد في الكود |
| الكاميرا / الميكروفون | لا يوجد |
| تاريخ المتصفح | لا يوجد |
| بيانات التطبيقات الأخرى | الـ NotificationListener مُقيَّد بالتطبيقات التي يختارها المستخدم |

---

## مشاركة البيانات مع أطراف ثالثة

| الجهة | البيانات | الغرض | مشروط بـ |
|-------|---------|--------|---------|
| Google (Google Mobile Ads SDK) | معرّف الإعلان، بيانات استخدام قياسية لعرض الإعلانات (راجع [سياسة بيانات AdMob](https://support.google.com/admob/answer/6128543)) | عرض إعلانات بانر/بينية داخل التطبيق | دائمًا (ما عدا مستخدمي Premium — بدون إعلانات) |

> فيتشر "الفهم الذكي" (Anthropic Claude API عبر Cloudflare Worker) اتشال
> بالكامل من التطبيق حاليًا — لا يوجد أي مشاركة بيانات معه الآن. راجع
> docs/ai-backend.md لو رجّعناه في أبديت لاحقة.

---

## الأمان

- **البيانات مشفرة أثناء الإرسال:** نعم (HTTPS/TLS)
- **البيانات مشفرة على الجهاز:** تعتمد على SharedPreferences القياسي (مشفر بتشفير Android الافتراضي)
- **المستخدم يتحكم في بياناته:** نعم (مسح البيانات داخل التطبيق)

---

## تنبيه مهم لـ Play Console

تطبيقات SMS تتطلب إكمال **Permissions Declaration Form** في Play Console، وتوضيح:

1. **الغرض من READ_SMS/RECEIVE_SMS:** قراءة رسائل البنوك والمحافظ الإلكترونية لاستخراج بيانات المعاملات المالية تلقائيًا.
2. **هل البيانات تُشارَك؟** لا — التحليل كله محلي على الجهاز (Rule Engine).
3. **هل تُستخدَم للإعلانات؟** بيانات SMS/الإشعارات المالية نفسها لا — لكن
   التطبيق يعرض إعلانات AdMob عامة (غير مبنية على محتوى الرسائل) لغير
   مشتركي Premium.
4. **هل تُشارَك مع أطراف ثالثة؟** Google (AdMob فقط لعرض الإعلانات) —
   وليس بيع البيانات.

---

## مراجع الكود (للتحقق)

| الادعاء | الملف |
|--------|------|
| SMS filtered by sender | `lib/financial_engine/policy/source_policy.dart` |
| Notification filtered by package | `lib/financial_engine/ai/ai_assisted_ingestion.dart:ingestNotification()` |
| Data stored locally only | `lib/financial_engine/engine/local_store.dart` |
| AI sends text+sender only | `lib/financial_engine/ai/ai_backend_client.dart:analyze()` |
| AI is optional toggle | `lib/financial_engine/ai/ai_settings_store.dart` |
| Backup is manual copy/paste only, no external service | `lib/financial_engine/engine/backup_service.dart` + `lib/features/settings/settings_screen.dart:_BackupSection` |
