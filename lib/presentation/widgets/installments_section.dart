import 'package:flutter/material.dart';

import '../../core/app_text.dart';
import '../../core/app_theme.dart';
import '../../core/utils/installment_calculator.dart';
import '../../data/models/account_model.dart';
import '../../data/models/bank_model.dart';
import '../utils/currency_formatter.dart';

/// The answers to "how is this card purchase paid?", shared by every form
/// that can record one: new transaction, captured-message review and edit.
///
/// Owned by the form's State, which disposes it.
class InstallmentOptions {
  InstallmentOptions({
    this.enabled = false,
    this.numCuotas = 12,
    this.interestFree = true,
    double? monthlyRatePercent,
  }) : rateController = TextEditingController(
          text: (monthlyRatePercent ?? 0) > 0
              ? monthlyRatePercent!.toStringAsFixed(3)
              : '',
        );

  /// Seeded from an existing installment purchase.
  factory InstallmentOptions.fromPurchase({
    required int? numCuotas,
    required bool? hasInterest,
    required double? interestRate,
  }) =>
      InstallmentOptions(
        enabled: true,
        numCuotas: numCuotas ?? 12,
        interestFree: !(hasInterest ?? false),
        monthlyRatePercent: (interestRate ?? 0) * 100,
      );

  static const cuotasOptions = [2, 3, 6, 9, 12, 18, 24, 36, 48];

  bool enabled;
  int numCuotas;
  bool interestFree;
  final TextEditingController rateController;

  /// Monthly rate as a decimal (0.025 for 2.5 %), 0 when interest-free.
  double get monthlyRate => interestFree
      ? 0.0
      : (double.tryParse(rateController.text.replaceAll(',', '')) ?? 0.0) /
          100.0;

  /// Fills the rate in from the card's default the first time it is needed,
  /// leaving anything the user typed alone.
  void seedRate(Account? account) {
    final defaultRate =
        (account?.creditCardRules?.defaultInstallmentRate ?? 0.0) * 100;
    if (rateController.text.isEmpty && defaultRate > 0) {
      rateController.text = defaultRate.toStringAsFixed(3);
    }
  }

  void dispose() => rateController.dispose();
}

/// Installment controls plus a preview of the schedule they produce.
///
/// With [showToggle] (the default) it starts as a single "Pay in
/// installments" checkbox; without it the options are always open, for an
/// existing installment purchase. Mutates [options] and then calls
/// [onChanged], in which the form rebuilds.
class InstallmentsSection extends StatelessWidget {
  const InstallmentsSection({
    super.key,
    required this.options,
    required this.account,
    required this.amount,
    required this.currency,
    required this.purchaseDate,
    required this.onChanged,
    this.showToggle = true,
    this.toggleLabel = 'Pay in installments',
    this.toggleSubtitle,
  });

  final InstallmentOptions options;
  final Account? account;
  final double amount;
  final String currency;
  final DateTime purchaseDate;
  final VoidCallback onChanged;
  final bool showToggle;
  final String toggleLabel;
  final String? toggleSubtitle;

  void _update(void Function() change) {
    change();
    onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final open = !showToggle || options.enabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(),
        if (showToggle)
          CheckboxListTile(
            title: Text(toggleLabel),
            subtitle: toggleSubtitle == null
                ? null
                : Text(toggleSubtitle!, style: AppText.caption),
            value: options.enabled,
            onChanged: (v) => _update(() {
              options.enabled = v ?? false;
              if (options.enabled) options.seedRate(account);
            }),
            contentPadding: EdgeInsets.zero,
          )
        else ...[
          const Text('Installment settings', style: AppText.cardName),
          const SizedBox(height: 8),
        ],
        if (open) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            value: InstallmentOptions.cuotasOptions.contains(options.numCuotas)
                ? options.numCuotas
                : 12,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Number of installments',
              border: OutlineInputBorder(),
            ),
            items: InstallmentOptions.cuotasOptions
                .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
                .toList(),
            onChanged: (v) => _update(() => options.numCuotas = v!),
          ),
          const SizedBox(height: 12),
          CheckboxListTile(
            title: const Text('Interest-free'),
            value: options.interestFree,
            onChanged: (v) => _update(() {
              options.interestFree = v ?? true;
              if (!options.interestFree) options.seedRate(account);
            }),
            contentPadding: EdgeInsets.zero,
          ),
          if (!options.interestFree) ...[
            const SizedBox(height: 8),
            TextFormField(
              controller: options.rateController,
              decoration: const InputDecoration(
                labelText: 'Monthly interest rate (%)',
                suffixText: '%',
                border: OutlineInputBorder(),
                hintText: 'e.g. 2.500',
              ),
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => onChanged(),
              validator: (v) {
                if (!open || options.interestFree) return null;
                final parsed = double.tryParse(v?.replaceAll(',', '') ?? '');
                if (parsed == null || parsed < 0) {
                  return 'Enter a valid rate (0 or greater)';
                }
                return null;
              },
            ),
          ],
          const SizedBox(height: 12),
          _SchedulePreview(
            options: options,
            account: account,
            amount: amount,
            currency: currency,
            purchaseDate: purchaseDate,
          ),
        ],
      ],
    );
  }
}

class _SchedulePreview extends StatelessWidget {
  const _SchedulePreview({
    required this.options,
    required this.account,
    required this.amount,
    required this.currency,
    required this.purchaseDate,
  });

  final InstallmentOptions options;
  final Account? account;
  final double amount;
  final String currency;
  final DateTime purchaseDate;

  @override
  Widget build(BuildContext context) {
    final rules = account?.creditCardRules;
    if (rules == null) {
      return const Text(
        'This card has no billing rules configured, so it cannot be split '
        'into installments yet.',
        style: AppText.caption,
      );
    }
    if (amount <= 0) {
      return const Text(
        'Enter an amount to see the installment preview.',
        style: AppText.caption,
      );
    }

    // A preview only: the bank (and its holiday shifts) is resolved when the
    // purchase is saved, so dates here may move by a business day.
    List<InstallmentScheduleEntry> entries;
    try {
      entries = InstallmentCalculator.generateSchedule(
        purchaseDate: purchaseDate,
        rules: rules,
        bank: Bank(id: '0', name: '', code: ''),
        numCuotas: options.numCuotas,
        hasInterest: !options.interestFree,
        monthlyRate: options.monthlyRate,
        principal: amount,
      );
    } catch (_) {
      return const SizedBox();
    }

    Widget cell(String text, {TextStyle style = AppText.caption}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
          child: Text(text, style: style),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Installment schedule preview', style: AppText.cardName),
        const SizedBox(height: 6),
        Table(
          columnWidths: const {
            0: FixedColumnWidth(32),
            1: FlexColumnWidth(),
            2: FlexColumnWidth(),
            3: FlexColumnWidth(),
          },
          children: [
            TableRow(
              decoration:
                  BoxDecoration(color: context.muted.withValues(alpha: 0.12)),
              children: [
                cell('#', style: AppText.badge),
                cell('Amount', style: AppText.badge),
                cell('Period', style: AppText.badge),
                cell('Payment date', style: AppText.badge),
              ],
            ),
            for (final e in entries)
              TableRow(children: [
                cell('${e.number}'),
                cell(CurrencyFormatter.format(e.amount, currency: currency)),
                cell(e.billingPeriod),
                cell('${e.paymentDate.day}/${e.paymentDate.month}/'
                    '${e.paymentDate.year}'),
              ]),
          ],
        ),
      ],
    );
  }
}
