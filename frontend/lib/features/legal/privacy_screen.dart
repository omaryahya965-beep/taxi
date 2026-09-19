import 'package:flutter/material.dart';

import '../../core/constants/app_strings.dart';

class PrivacyScreen extends StatelessWidget {
  const PrivacyScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(AppStrings.privacy)),
      body: const Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'يعرض هذا التطبيق مواقع السيرفسات والركاب المنتظرين بهدف تنسيق السيرفسات المحلية على خطوط السيرفس المتاحة في التطبيق.\n\n'
          'لا نعرض اسم الراكب ولا رقم هاتفه على الخريطة.\n'
          'يتم تقريب موقع الراكب للحفاظ على الخصوصية.\n'
          'لا نبيع البيانات لأطراف ثالثة في هذه النسخة.\n'
          'يمكنك إلغاء الانتظار أو إنهاء السيرفس في أي وقت لإيقاف مشاركة الموقع.',
        ),
      ),
    );
  }
}

class TermsScreen extends StatelessWidget {
  const TermsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(AppStrings.terms)),
      body: const Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'التطبيق أداة تنسيق محلية للسيرفسات وليس خدمة حجز أو دفع أو توصيل خاص.\n'
          'المستخدم مسؤول عن استخدام الطريق بأمان واحترام القوانين المحلية.\n'
          'المواقع المعروضة تقريبية وقد تتأخر بسبب الشبكة أو GPS.',
        ),
      ),
    );
  }
}

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(AppStrings.about)),
      body: const Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'دليل السيرفسات يربط الركاب والسائقين على خطوط السيرفس المتاحة في التطبيق.\n'
          'الراكب يرى السيارات المتاحة، والسائق يرى أماكن الانتظار، بدون حجز أو تسعير.',
        ),
      ),
    );
  }
}
