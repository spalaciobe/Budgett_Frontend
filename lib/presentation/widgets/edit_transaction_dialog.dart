import 'package:flutter/material.dart';
import 'package:budgett_frontend/core/utils/error_messages.dart';
import 'package:budgett_frontend/core/app_spacing.dart';
import 'package:budgett_frontend/presentation/utils/currency_formatter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:budgett_frontend/data/models/account_model.dart';
import 'package:budgett_frontend/data/models/transaction_model.dart';
import 'package:budgett_frontend/data/models/recurring_transaction_model.dart';
import 'package:budgett_frontend/data/repositories/bank_repository.dart';
import 'package:budgett_frontend/core/utils/credit_card_calculator.dart';
import 'package:budgett_frontend/presentation/providers/finance_provider.dart';
import 'package:budgett_frontend/presentation/providers/fx_rate_provider.dart';
import 'package:budgett_frontend/presentation/widgets/credit_card_billing_simulator.dart';
import '../../core/app_theme.dart';
import '../../core/app_text.dart';
import 'form_fields.dart';
import 'installments_section.dart';
import 'package:budgett_frontend/core/parsing/text_normalizer.dart';
import 'package:budgett_frontend/presentation/providers/message_capture_provider.dart';
import 'package:collection/collection.dart';
import 'package:budgett_frontend/data/models/merchant_alias_model.dart';

class EditTransactionDialog extends ConsumerStatefulWidget {
  final Transaction transaction;

  const EditTransactionDialog({super.key, required this.transaction});

  @override
  ConsumerState<EditTransactionDialog> createState() => _EditTransactionDialogState();
}

class _EditTransactionDialogState extends ConsumerState<EditTransactionDialog> {
  final _formKey = GlobalKey<FormState>();
  late TextEditingController _amountController;
  late TextEditingController _descriptionController;

  /// Whether saving should also teach the merchant memory this category.
  bool _rememberCategory = false;

  /// The description this row arrived with. The merchant rule is found from
  /// this, never from the edited text: renaming the movement and looking the
  /// rule up by the new name finds nothing and writes a second rule keyed on
  /// a name no bank ever sends.
  late final String _originalDescription = widget.transaction.description.trim();
  late TextEditingController _notesController;
  
  late DateTime _selectedDate;
  late String _selectedType;
  String? _selectedAccountId;
  String? _selectedTargetAccountId;
  String? _selectedCategoryId;
  String? _fundedByCategoryId; // Model B: expense paid out of a sinking fund
  String? _savingsContributionCategoryId; // Model B: transfer tagged as fund contribution
  bool _isReimbursement = false; // income that offsets a prior expense
  late String _status;
  late String _currency;
  bool _isUsdPayment = false;
  late TextEditingController _fxRateController;

  bool _isLoading = false;

  /// The purchase's installment plan when editing an installment parent;
  /// otherwise the "convert to installments" choice for a card expense.
  late final InstallmentOptions _installments;

  // Recurrence state (user can promote this transaction to a recurring one)
  bool _isRecurring = false;
  String _frequency = 'monthly';

  @override
  void initState() {
    super.initState();
    final t = widget.transaction;
    _currency = t.currency;
    _amountController = TextEditingController(
        text: CurrencyFormatter.format(t.amount, includeSymbol: false, currency: t.currency));
    _descriptionController = TextEditingController(text: t.description);
    _notesController = TextEditingController(text: t.notes ?? '');
    _fxRateController = TextEditingController(
        text: t.fxRate != null ? t.fxRate!.toStringAsFixed(0) : '');

    _selectedDate = t.date;
    _selectedType = t.type;
    _selectedAccountId = t.accountId;
    _selectedTargetAccountId = t.targetAccountId;
    _selectedCategoryId = t.subCategoryId ?? t.categoryId;
    _fundedByCategoryId = t.fundedByCategoryId;
    // For a transfer that already carries a category_id, treat it as the
    // savings-fund contribution (transfers don't have any other category UX).
    _savingsContributionCategoryId =
        t.type == 'transfer' ? t.categoryId : null;
    _isReimbursement =
        t.type == 'income' && t.movementType == 'reimbursement';
    _status = t.status;
    _isUsdPayment = t.isCrossCurrencyPayment;

    _installments = t.isInstallmentParent
        ? InstallmentOptions.fromPurchase(
            numCuotas: t.numCuotas,
            hasInterest: t.hasInterest,
            interestRate: t.interestRate,
          )
        : InstallmentOptions();
  }

  @override
  void dispose() {
    _amountController.dispose();
    _descriptionController.dispose();
    _notesController.dispose();
    _fxRateController.dispose();
    _installments.dispose();
    super.dispose();
  }

  Account? get _selectedAccount => _flattenAccounts(
          ref.read(accountsProvider).valueOrNull ?? const [])
      .firstWhereOrNull((a) => a.id == _selectedAccountId);

  /// A single card expense can be turned into an installment purchase —
  /// most often one recorded as a plain charge before the bank's "a N
  /// cuotas" was noticed. Cuotas and card payments cannot.
  bool get _canConvertToInstallments {
    final t = widget.transaction;
    return !t.isInstallmentParent &&
        !t.isInstallmentChild &&
        !t.isCreditCardPayment &&
        t.type == 'expense' &&
        _selectedType == 'expense' &&
        _selectedAccount?.type == 'credit_card';
  }

  bool get _convertsToInstallments =>
      _installments.enabled && _canConvertToInstallments;

  /// Flattens the parent/pocket tree so pockets are selectable alongside
  /// top-level accounts.
  List<Account> _flattenAccounts(List<Account> accounts) {
    final out = <Account>[];
    for (final a in accounts) {
      out.add(a);
      out.addAll(a.pockets);
    }
    return out;
  }

  /// Builds dropdown items with pockets indented under their parent.
  List<DropdownMenuItem<String>> _buildAccountItems(
    List<Account> accounts, {
    String? excludeId,
  }) {
    final items = <DropdownMenuItem<String>>[];
    for (final a in accounts) {
      if (a.id != excludeId) {
        items.add(DropdownMenuItem(
          value: a.id,
          child: Text(
            a.name,
            style: AppText.subtitle,
            overflow: TextOverflow.fade,
          ),
        ));
      }
      for (final p in a.pockets) {
        if (p.id == excludeId) continue;
        items.add(DropdownMenuItem(
          value: p.id,
          child: Row(
            children: [
              const SizedBox(width: 16),
              Icon(Icons.subdirectory_arrow_right,
                  size: 12,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.5)),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  p.name,
                  style: AppText.subtitle,
                  overflow: TextOverflow.fade,
                ),
              ),
            ],
          ),
        ));
      }
    }
    return items;
  }

  Future<void> _selectDate(BuildContext context) async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(2030),
    );
    if (picked != null && picked != _selectedDate) {
      setState(() {
        _selectedDate = picked;
      });
    }
  }

  Future<void> _updateTransaction() async {
    if (!_formKey.currentState!.validate()) return;
    if (_selectedAccountId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select an account')),
      );
      return;
    }

    if (_selectedType == 'transfer' && _selectedTargetAccountId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select a destination account for transfer')),
      );
      return;
    }

    setState(() => _isLoading = true);

    final transactionData = <String, dynamic>{
      'account_id': _selectedAccountId,
      'amount': CurrencyFormatter.parse(_amountController.text, currency: _currency),
      'description': _descriptionController.text,
      'date': _selectedDate.toIso8601String().split('T')[0],
      'type': _selectedType,
      'status': _status,
      'currency': _currency,
      'target_account_id': _selectedType == 'transfer' ? _selectedTargetAccountId : null,
      'movement_type': null,
      'notes': _notesController.text.isNotEmpty ? _notesController.text : null,
    };

    // Cross-currency payment fields
    if (_isUsdPayment && _selectedType == 'transfer') {
      final rate = double.tryParse(_fxRateController.text.replaceAll(',', ''));
      if (rate != null && rate > 0) {
        transactionData['target_currency'] = 'USD';
        transactionData['fx_rate'] = rate;
      }
    } else {
      transactionData['target_currency'] = null;
      transactionData['fx_rate'] = null;
    }

    // Recalculate billing period for CC transactions
    try {
      final accounts = ref.read(accountsProvider).valueOrNull ?? [];
      final account = _flattenAccounts(accounts).firstWhereOrNull((a) => a.id == _selectedAccountId);
      // Installment cuotas keep the cycle their schedule (or a prepayment)
      // gave them: they are dated on a cut-off day, which some banks bill in
      // the next cycle, so re-deriving it from the date would move them.
      if (account != null &&
          account.type == 'credit_card' &&
          account.creditCardRules != null &&
          widget.transaction.parentTransactionId == null) {
        final bank = await ref.read(bankRepositoryProvider).getBanks().then(
            (banks) => banks.firstWhereOrNull((b) => b.id == account.creditCardRules!.bankId));
        if (bank != null) {
          final billingPeriod = CreditCardCalculator.determineBillingPeriod(
              _selectedDate, account.creditCardRules!, bank);
          final parts = billingPeriod.split('-');
          final cutoff = CreditCardCalculator.calculateCutoffDate(
              account.creditCardRules!, bank, int.parse(parts[0]), int.parse(parts[1]));
          final payment = CreditCardCalculator.calculatePaymentDate(
              account.creditCardRules!, bank, cutoff);
          transactionData['periodo_facturacion'] = billingPeriod;
          transactionData['fecha_corte_calculada'] = cutoff.toIso8601String();
          transactionData['fecha_pago_calculada'] = payment.toIso8601String();
        }
      }
    } catch (_) {}
    
    // Logic to distinguish Category vs SubCategory ID (Unified Dropdown)
    if (_selectedType != 'transfer' && _selectedCategoryId != null) {
        final categories = ref.read(categoriesProvider).value ?? [];
        String? finalCategoryId;
        String? finalSubCategoryId;

        // Check if it's a main category
        try {
          final cat = categories.firstWhere((c) => c.id == _selectedCategoryId);
          finalCategoryId = cat.id;
        } catch (_) {
          // Not a main category, check subcategories
          for (final cat in categories) {
             if (cat.subCategories != null) {
               try {
                 final sub = cat.subCategories!.firstWhere((s) => s.id == _selectedCategoryId);
                 finalCategoryId = cat.id;
                 finalSubCategoryId = sub.id;
                 break;
               } catch (_) {}
             }
          }
        }
        
        if (finalCategoryId != null) {
          transactionData['category_id'] = finalCategoryId;
          transactionData['sub_category_id'] = finalSubCategoryId; // Can be null
        }
    } else {
       transactionData['category_id'] = null;
       transactionData['sub_category_id'] = null;
    }

    // Sinking-fund linkage (Model B). Always emit the field so unsetting works.
    transactionData['funded_by_category_id'] =
        _selectedType == 'expense' ? _fundedByCategoryId : null;
    if (_selectedType == 'transfer') {
      transactionData['category_id'] = _savingsContributionCategoryId;
      transactionData['movement_type'] =
          _savingsContributionCategoryId != null ? 'savings' : null;
    }
    if (_selectedType == 'income' && _isReimbursement) {
      transactionData['movement_type'] = 'reimbursement';
    }

    try {
      final repo = ref.read(financeRepositoryProvider);

      if (widget.transaction.isInstallmentParent || _convertsToInstallments) {
        // Installment parent: regenerate schedule. Plain expense being
        // converted: replace it with a new installment purchase.
        final accounts = ref.read(accountsProvider).valueOrNull ?? [];
        final account = _flattenAccounts(accounts)
            .firstWhereOrNull((a) => a.id == _selectedAccountId);
        if (account?.creditCardRules == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                  content: Text('This card has no billing rules configured.')),
            );
          }
          setState(() => _isLoading = false);
          return;
        }
        final bank = await ref.read(bankRepositoryProvider).getBanks().then(
              (banks) => banks.firstWhereOrNull(
                  (b) => b.id == account!.creditCardRules!.bankId),
            );
        if (bank == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                  content: Text('Could not load bank rules.')),
            );
          }
          setState(() => _isLoading = false);
          return;
        }
        final String? finalCategoryId = transactionData['category_id'] as String?;
        final String? finalSubCategoryId =
            transactionData['sub_category_id'] as String?;
        final t = widget.transaction;
        final amount =
            CurrencyFormatter.parse(_amountController.text, currency: _currency);
        final notes =
            _notesController.text.isNotEmpty ? _notesController.text : null;

        // The merchant, expense group and movement type have no field in
        // this dialog, so they are carried over as they are. They used to
        // be passed as null, which wiped them on every edit of a purchase.
        if (t.isInstallmentParent) {
          await repo.updateInstallmentPurchase(
            parentId: t.id,
            accountId: _selectedAccountId!,
            amount: amount,
            numCuotas: _installments.numCuotas,
            hasInterest: !_installments.interestFree,
            interestRate: _installments.monthlyRate,
            purchaseDate: _selectedDate,
            currency: _currency,
            description: _descriptionController.text,
            rules: account!.creditCardRules!,
            bank: bank,
            categoryId: finalCategoryId,
            subCategoryId: finalSubCategoryId,
            expenseGroupId: t.expenseGroupId,
            notes: notes,
            place: t.place,
            movementType: t.movementType,
            status: _status,
          );
        } else {
          await repo.convertToInstallmentPurchase(
            transactionId: t.id,
            accountId: _selectedAccountId!,
            amount: amount,
            numCuotas: _installments.numCuotas,
            hasInterest: !_installments.interestFree,
            interestRate: _installments.monthlyRate,
            purchaseDate: _selectedDate,
            currency: _currency,
            description: _descriptionController.text,
            rules: account!.creditCardRules!,
            bank: bank,
            categoryId: finalCategoryId,
            subCategoryId: finalSubCategoryId,
            expenseGroupId: finalCategoryId != null ? t.expenseGroupId : null,
            notes: notes,
            place: t.place,
            movementType: t.movementType,
            status: _status,
          );
        }
      } else {
        await repo.updateTransaction(widget.transaction.id, transactionData);
      }

      if (_isRecurring && !_convertsToInstallments) {
        DateTime nextDate = _selectedDate;
        switch (_frequency) {
          case 'daily':
            nextDate = nextDate.add(const Duration(days: 1));
            break;
          case 'weekly':
            nextDate = nextDate.add(const Duration(days: 7));
            break;
          case 'biweekly':
            nextDate = nextDate.add(const Duration(days: 14));
            break;
          case 'monthly':
            nextDate = DateTime(nextDate.year, nextDate.month + 1, nextDate.day);
            break;
          case 'yearly':
            nextDate = DateTime(nextDate.year + 1, nextDate.month, nextDate.day);
            break;
        }

        final recurringData = RecurringTransaction(
          id: '',
          description: _descriptionController.text,
          amount: CurrencyFormatter.parse(_amountController.text, currency: _currency),
          categoryId: transactionData['category_id'] as String?,
          accountId: _selectedAccountId,
          type: _selectedType,
          frequency: _frequency,
          nextRunDate: nextDate,
          isActive: true,
          currency: _currency,
        );

        await repo.addRecurringTransaction(recurringData);
        ref.invalidate(recurringTransactionsProvider);
      }

      if (_rememberCategory) await _teachCategory();

      ref.invalidate(recentTransactionsProvider);
      ref.invalidate(accountsProvider);
      ref.invalidate(budgetsProvider);
      ref.invalidate(categoryAccumulatedBalancesProvider); // Budgets might change

      if (mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(_convertsToInstallments
                  ? 'Converted to ${_installments.numCuotas} installments'
                  : _isRecurring
                      ? 'Transaction updated and recurrence created'
                      : 'Transaction updated successfully')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Writes (or updates) the merchant rule behind this movement.
  ///
  /// The pattern has to be a normalizeMerchant() key — that function's output
  /// is the stored format for every alias, so writing a raw string here would
  /// create a rule that never matches anything.
  Future<void> _teachCategory() async {
    final name = _descriptionController.text.trim();
    final categoryId = _selectedCategoryId;
    if (name.isEmpty || categoryId == null) return;

    final categories = ref.read(categoriesProvider).valueOrNull ?? [];
    String? parentId;
    String? subId;
    for (final c in categories) {
      if (c.id == categoryId) {
        parentId = c.id;
        break;
      }
      final sub = c.subCategories?.where((s) => s.id == categoryId).firstOrNull;
      if (sub != null) {
        parentId = c.id;
        subId = sub.id;
        break;
      }
    }
    if (parentId == null) return;

    try {
      final repo = ref.read(messageCaptureRepositoryProvider);
      final aliases = await repo.getAliases();
      final captureId = widget.transaction.capturedMessageId;
      final origin =
          captureId == null ? null : await repo.captureOrigin(captureId);
      final existing = _findRule(aliases, origin);

      if (existing != null) {
        // Only the rule's meaning changes; its `pattern` stays the bank's own
        // text, which is what future messages are matched on. The name follows
        // the edit, so renaming the movement renames the merchant.
        await repo.updateAlias(existing.id, {
          'category_id': parentId,
          'sub_category_id': subId,
          if (name != existing.displayName) 'display_name': name,
        });
      } else {
        // Key the new rule on the bank's text when we have it. Falling back to
        // the name only makes sense for a movement typed by hand, where there
        // is no bank text to match on in the first place.
        await repo.upsertAlias(
          pattern:
              origin?.merchantKey ?? normalizeMerchant(_originalDescription),
          displayName: name,
          categoryId: parentId,
          subCategoryId: subId,
        );
      }
      ref.invalidate(merchantAliasesProvider);
    } catch (e) {
      // A failed rule must not lose the edit that was just saved.
      debugPrint('Could not save merchant rule: $e');
    }
  }

  /// The rule this movement was filed by, if there is one.
  MerchantAlias? _findRule(
    List<MerchantAlias> aliases,
    ({String? aliasId, String? merchantKey})? origin,
  ) =>
      MerchantAlias.resolveForMovement(
        aliases,
        aliasId: origin?.aliasId,
        merchantKey: origin?.merchantKey,
        recordedName: _originalDescription,
      );

  Future<void> _deleteTransaction() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Transaction?'),
        content: const Text('Are you sure you want to delete this transaction? Account balances will be reverted.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    setState(() => _isLoading = true);

    try {
      await ref.read(financeRepositoryProvider).deleteTransaction(widget.transaction.id);
      
      ref.invalidate(recentTransactionsProvider);
      ref.invalidate(accountsProvider);
      ref.invalidate(budgetsProvider);
      ref.invalidate(categoryAccumulatedBalancesProvider);
      
      if (mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Transaction deleted successfully')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Kept alive (it auto-disposes) so the COP/USD toggle has a rate to hand.
    ref.watch(fxRateProvider);
    // Swap legs are part of a linked pair (shared swap_group_id) and must be
    // edited together, which this generic dialog doesn't support. Render a
    // read-only explanation instead of crashing on the type dropdown.
    if (widget.transaction.type == 'swap') {
      return Dialog(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 420),
          padding: kDialogPadding,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('Swap transaction'),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'This row is one leg of a linked swap and can\'t be edited '
                'here. To change it, open the investment account and delete '
                'the swap, then re-create it.',
              ),
            ],
          ),
        ),
      );
    }

    final accountsAsync = ref.watch(accountsProvider);
    final categoriesAsync = ref.watch(categoriesProvider);

    return Dialog(
      insetPadding: EdgeInsets.symmetric(
        horizontal: MediaQuery.of(context).size.width * 0.025,
        vertical: 24,
      ),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 700),
        padding: kDialogPadding,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.transaction.isInstallmentParent
                          ? 'Edit Installment Purchase'
                          : 'Edit Transaction',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Installment child banner
              if (widget.transaction.isInstallmentChild) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .primaryContainer
                        .withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.credit_card, size: 16),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Installment ${widget.transaction.installmentNumber} of ${widget.transaction.numCuotas} — generated from purchase',
                          style: AppText.subtitle,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('Open parent purchase'),
                  onPressed: () async {
                    final parentId = widget.transaction.parentTransactionId;
                    if (parentId == null) return;
                    final parent = await ref
                        .read(financeRepositoryProvider)
                        .getInstallmentParent(parentId);
                    if (!mounted || parent == null) return;
                    Navigator.of(context).pop();
                    showDialog(
                      context: context,
                      builder: (_) =>
                          EditTransactionDialog(transaction: parent),
                    );
                  },
                ),
                const SizedBox(height: 8),
              ],

              // Installment parent warning
              if (widget.transaction.isInstallmentParent) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .tertiaryContainer
                        .withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.info_outline, size: 16),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Editing this installment purchase will regenerate all future installments. Paid cuotas will keep their status.',
                          style: AppText.caption,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],

              const SizedBox(height: 8),

              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // What kind of transaction: first, because it decides
                      // which of the fields below apply at all.
                      TransactionTypeSelector(
                        value: _selectedType,
                        onChanged: (v) => setState(() {
                          _selectedType = v;
                          if (!widget.transaction.isInstallmentParent) {
                            _installments.enabled = false;
                          }
                          if (_selectedType != 'income') {
                            _isReimbursement = false;
                          }
                        }),
                      ),
                      const SizedBox(height: kSpaceSection),

                      // Currency toggle (CC transactions)
                      Builder(builder: (context) {
                        final accounts = ref.watch(accountsProvider).valueOrNull ?? [];
                        final account = _flattenAccounts(accounts)
                            .firstWhereOrNull((a) => a.id == _selectedAccountId);
                        final isCC = account?.type == 'credit_card';
                        if (!isCC ||
                            (_selectedType != 'expense' &&
                                _selectedType != 'income')) {
                          return const SizedBox();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: FormSegmentedButton<String>(
                            segments: const [
                              ButtonSegment(value: 'COP', label: Text('COP')),
                              ButtonSegment(value: 'USD', label: Text('USD')),
                            ],
                            selected: {_currency},
                            onChanged: (v) {
                              if (v == _currency) return;
                              convertAmountOnCurrencyToggle(
                                context,
                                _amountController,
                                from: _currency,
                                to: v,
                                usdCop:
                                    ref.read(fxRateProvider).valueOrNull?.rate,
                              );
                              setState(() => _currency = v);
                            },
                          ),
                        );
                      }),

                      AmountField(
                        controller: _amountController,
                        currency: _currency,
                        enabled: !widget.transaction.isInstallmentChild,
                        label: widget.transaction.isInstallmentChild
                            ? 'Amount (managed by parent purchase)'
                            : 'Amount',
                        // The installment preview is computed from it.
                        onChanged: (_) {
                          if (widget.transaction.isInstallmentParent ||
                              _installments.enabled) {
                            setState(() {});
                          }
                        },
                      ),
                      const SizedBox(height: 10),

                      // Description
                      TextFormField(
                        controller: _descriptionController,
                        decoration: const InputDecoration(
                          labelText: 'Description',
                          border: OutlineInputBorder(),
                        ),
                        validator: (value) => value?.isEmpty ?? true ? 'Required' : null,
                      ),
                      const SizedBox(height: 10),

                      // Account
                      accountsAsync.when(
                        data: (accounts) {
                          final selectedAccount = _selectedAccountId == null
                              ? null
                              : _flattenAccounts(accounts).firstWhereOrNull(
                                  (a) => a.id == _selectedAccountId);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              DropdownButtonFormField<String>(
                                value: _selectedAccountId,
                                isExpanded: true,
                                decoration: const InputDecoration(
                                  labelText: 'Account',
                                  border: OutlineInputBorder(),
                                ),
                                items: _buildAccountItems(accounts),
                                onChanged: (value) => setState(() => _selectedAccountId = value),
                              ),
                              if (selectedAccount != null &&
                                  selectedAccount.type == 'credit_card' &&
                                  selectedAccount.creditCardRules != null)
                                CreditCardBillingSubtitle(
                                  account: selectedAccount,
                                  transactionDate: _selectedDate,
                                ),
                            ],
                          );
                        },
                        loading: () => const CircularProgressIndicator(),
                        error: (e, s) => Text(friendlyError(e)),
                      ),
                      const SizedBox(height: 10),

                      // Category
                      if (_selectedType != 'transfer')
                        categoriesAsync.when(
                          data: (categories) {
                            final categoryTypeForFilter =
                                (_selectedType == 'income' && _isReimbursement)
                                    ? 'expense'
                                    : _selectedType;
                            final filteredCategories = categories.where((cat) => cat.type == categoryTypeForFilter).toList();
                            
                            final List<DropdownMenuItem<String>> dropdownItems = [];
                            for (final cat in filteredCategories) {
                              if (cat.subCategories != null && cat.subCategories!.isNotEmpty) {
                                for (final sub in cat.subCategories!) {
                                  dropdownItems.add(DropdownMenuItem(
                                    value: sub.id,
                                    child: Text('${cat.name} > ${sub.name}', style: AppText.subtitle),
                                  ));
                                }
                              } else {
                                dropdownItems.add(DropdownMenuItem(
                                  value: cat.id,
                                  child: Text(cat.name, style: AppText.subtitle),
                                ));
                              }
                            }
                            
                            // Validate selection exists in new list (type change handling)
                            // If simpler check needed:
                            bool selectionExists = dropdownItems.any((item) => item.value == _selectedCategoryId);
                            String? currentValue = selectionExists ? _selectedCategoryId : null;
                            
                            return DropdownButtonFormField<String>(
                              value: currentValue,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Category',
                                border: OutlineInputBorder(),
                              ),
                              items: dropdownItems,
                              onChanged: (value) => setState(() => _selectedCategoryId = value),
                            );
                          },
                          loading: () => const CircularProgressIndicator(),
                          error: (e, s) => Text(friendlyError(e)),
                        ),
                      if (_selectedType != 'transfer') const SizedBox(height: 10),

                      // Teaching the rule where the mistake is visible. The
                      // merchant memory already existed — it is what made this
                      // purchase land in a category at all — but the only way
                      // to correct one was Settings → Capture, a screen away
                      // from the transaction that looks wrong.
                      if (_selectedType != 'transfer' &&
                          _selectedCategoryId != null &&
                          _descriptionController.text.trim().isNotEmpty) ...[
                        CheckboxListTile(
                          value: _rememberCategory,
                          onChanged: (v) =>
                              setState(() => _rememberCategory = v ?? false),
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          dense: true,
                          title: Text(
                            _descriptionController.text.trim() ==
                                    _originalDescription
                                ? 'Always use this category for '
                                    '"$_originalDescription"'
                                : 'Always call this '
                                    '"${_descriptionController.text.trim()}" '
                                    'and use this category',
                            style: AppText.subtitle,
                          ),
                          subtitle: Text(
                            _descriptionController.text.trim() ==
                                    _originalDescription
                                ? 'Future captured messages from this merchant '
                                    'are filed here automatically.'
                                : 'Applies to future messages. Movements '
                                    'already recorded keep their name — '
                                    'Settings → Capture renames those.',
                            style: AppText.caption.copyWith(color: context.muted),
                          ),
                        ),
                        const SizedBox(height: 10),
                      ],

                      // Target Account
                      if (_selectedType == 'transfer')
                        accountsAsync.when(
                          data: (accounts) => DropdownButtonFormField<String>(
                            value: _selectedTargetAccountId,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: 'Destination Account',
                              border: OutlineInputBorder(),
                            ),
                            items: _buildAccountItems(accounts,
                                excludeId: _selectedAccountId),
                            onChanged: (value) => setState(() => _selectedTargetAccountId = value),
                          ),
                          loading: () => const CircularProgressIndicator(),
                          error: (e, s) => Text(friendlyError(e)),
                        ),
                      if (_selectedType == 'transfer') const SizedBox(height: 10),

                      TransactionDateField(
                        value: _selectedDate,
                        onChanged: (d) => setState(() => _selectedDate = d),
                        firstDate: DateTime(2020),
                        lastDate: DateTime(2030),
                      ),
                      const SizedBox(height: 10),

                      // Installment plan: always open on an installment
                      // purchase; a toggle on a plain card expense.
                      if (widget.transaction.isInstallmentParent ||
                          _canConvertToInstallments) ...[
                        InstallmentsSection(
                          options: _installments,
                          account: _selectedAccount,
                          amount: CurrencyFormatter.parse(
                              _amountController.text,
                              currency: _currency),
                          currency: _currency,
                          purchaseDate: _selectedDate,
                          onChanged: () => setState(() {}),
                          showToggle:
                              !widget.transaction.isInstallmentParent,
                          toggleLabel: 'Convert to installments',
                          toggleSubtitle:
                              'Replaces this charge with a purchase split '
                              'into monthly cuotas',
                        ),
                        const SizedBox(height: 10),
                      ],

                      // Status, recurrence, reimbursements, sinking funds and notes:
                      // the answers most edits never change. One tap away,
                      // and already open when this transaction uses one.
                      MoreOptions(
                        initiallyOpen: _status == 'pending' ||
                            _isReimbursement ||
                            _fundedByCategoryId != null ||
                            _savingsContributionCategoryId != null ||
                            _isRecurring ||
                            _notesController.text.isNotEmpty,
                        children: [
                        FormSegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'paid', label: Text('Paid')),
                            ButtonSegment(
                                value: 'pending', label: Text('Pending')),
                          ],
                          selected: {
                            ['paid', 'pending'].contains(_status) ? _status : 'paid'
                          },
                          onChanged: (v) => setState(() => _status = v),
                        ),
                        const SizedBox(height: 10),

                        // Make recurring (not available for installment parent/child)
                        if (!widget.transaction.isInstallmentParent &&
                            !widget.transaction.isInstallmentChild &&
                            !_convertsToInstallments) ...[
                          const Divider(),
                          SwitchListTile(
                            title: const Text('Make recurring?'),
                            subtitle: const Text(
                                'Automatically create future transactions from this one'),
                            value: _isRecurring,
                            onChanged: (v) => setState(() => _isRecurring = v),
                            contentPadding: EdgeInsets.zero,
                          ),
                          if (_isRecurring) ...[
                            const SizedBox(height: 8),
                            DropdownButtonFormField<String>(
                              value: _frequency,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Frequency',
                                border: OutlineInputBorder(),
                              ),
                              items: const [
                                DropdownMenuItem(value: 'daily', child: Text('Daily')),
                                DropdownMenuItem(value: 'weekly', child: Text('Weekly')),
                                DropdownMenuItem(value: 'biweekly', child: Text('Biweekly')),
                                DropdownMenuItem(value: 'monthly', child: Text('Monthly')),
                                DropdownMenuItem(value: 'yearly', child: Text('Yearly')),
                              ],
                              onChanged: (v) => setState(() => _frequency = v!),
                            ),
                            const SizedBox(height: 10),
                          ],
                        ],

                        // Reimbursement toggle (income only).
                        if (_selectedType == 'income') ...[
                          SwitchListTile(
                            title: const Text('Is a reimbursement?'),
                            subtitle: const Text(
                                'Offsets the original expense category instead of counting as income'),
                            value: _isReimbursement,
                            onChanged: (v) => setState(() {
                              _isReimbursement = v;
                              _selectedCategoryId = null;
                            }),
                            contentPadding: EdgeInsets.zero,
                          ),
                          const SizedBox(height: 10),
                        ],

                        // Sinking-fund linkage (Model B): expense → funded by, transfer → contribution.
                        if (_selectedType == 'expense' || _selectedType == 'transfer')
                          categoriesAsync.when(
                            data: (categories) {
                              final savings = categories
                                  .where((c) => c.isSavings)
                                  .toList();
                              if (savings.isEmpty) return const SizedBox();
                              final isExpense = _selectedType == 'expense';
                              final selected = isExpense
                                  ? _fundedByCategoryId
                                  : _savingsContributionCategoryId;
                              final exists =
                                  savings.any((c) => c.id == selected);
                              return Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: DropdownButtonFormField<String?>(
                                  value: exists ? selected : null,
                                  isExpanded: true,
                                  decoration: InputDecoration(
                                    labelText: isExpense
                                        ? 'Funded by sinking fund (optional)'
                                        : 'Contribute to sinking fund (optional)',
                                    helperText: isExpense
                                        ? "Subtracts from the fund's accumulated balance instead of the category budget."
                                        : "Counts as this month's contribution toward the fund's target.",
                                    border: const OutlineInputBorder(),
                                  ),
                                  items: [
                                    const DropdownMenuItem<String?>(
                                        value: null, child: Text('None')),
                                    ...savings.map((c) =>
                                        DropdownMenuItem<String?>(
                                          value: c.id,
                                          child: Text(c.name,
                                              overflow: TextOverflow.fade),
                                        )),
                                  ],
                                  onChanged: (v) => setState(() {
                                    if (isExpense) {
                                      _fundedByCategoryId = v;
                                    } else {
                                      _savingsContributionCategoryId = v;
                                    }
                                  }),
                                ),
                              );
                            },
                            loading: () => const SizedBox(),
                            error: (_, __) => const SizedBox(),
                          ),

                        // Notes
                        TextFormField(
                          controller: _notesController,
                          decoration: const InputDecoration(
                            labelText: 'Notes (optional)',
                            border: OutlineInputBorder(),
                          ),
                          maxLines: 2,
                          // Child transactions: notes are always editable
                        ),
                        ],
                      ),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 10),

              // Actions
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  FilledButton(
                    onPressed: _isLoading ? null : _updateTransaction,
                    child: _isLoading
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                        : const Text('Save Changes'),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      TextButton.icon(
                        onPressed: _isLoading ? null : _deleteTransaction,
                        icon: Icon(Icons.delete, color: context.negative),
                        label: Text('Delete', style: TextStyle(color: context.negative)),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Cancel'),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

extension _ListExt<T> on List<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final e in this) {
      if (test(e)) return e;
    }
    return null;
  }
}
