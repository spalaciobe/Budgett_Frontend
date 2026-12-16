import 'package:flutter_test/flutter_test.dart';

import 'package:budgett_frontend/data/models/account_model.dart';
import 'package:budgett_frontend/presentation/widgets/installments_section.dart';

Account _card({double? defaultRate}) => Account.fromJson({
      'id': 'cc',
      'name': 'Card',
      'type': 'credit_card',
      'balance': 0,
      'credit_card_details': {
        'id': 'ccd',
        'account_id': 'cc',
        'banco_id': 'bank-1',
        'tipo_corte': 'fijo',
        'dia_corte_nominal': 15,
        'tipo_pago': 'fijo',
        'dia_pago_nominal': 30,
        if (defaultRate != null) 'default_installment_rate': defaultRate,
      },
    });

void main() {
  group('InstallmentOptions', () {
    test('an interest-free plan has a zero rate whatever was typed', () {
      final options = InstallmentOptions()..rateController.text = '2.5';
      expect(options.monthlyRate, 0.0);
      options.dispose();
    });

    test('a typed percentage becomes a monthly decimal', () {
      final options = InstallmentOptions(interestFree: false)
        ..rateController.text = '2.5';
      expect(options.monthlyRate, closeTo(0.025, 1e-9));
      options.dispose();
    });

    test('seeds the card default once and keeps what the user typed', () {
      final options = InstallmentOptions(interestFree: false);
      options.seedRate(_card(defaultRate: 0.0189));
      expect(options.rateController.text, '1.890');

      options.rateController.text = '3';
      options.seedRate(_card(defaultRate: 0.0189));
      expect(options.rateController.text, '3');
      options.dispose();
    });

    test('restores an existing purchase as open, with its rate in percent',
        () {
      final options = InstallmentOptions.fromPurchase(
        numCuotas: 6,
        hasInterest: true,
        interestRate: 0.02,
      );
      expect(options.enabled, isTrue);
      expect(options.numCuotas, 6);
      expect(options.interestFree, isFalse);
      expect(options.rateController.text, '2.000');
      expect(options.monthlyRate, closeTo(0.02, 1e-9));
      options.dispose();
    });
  });
}
