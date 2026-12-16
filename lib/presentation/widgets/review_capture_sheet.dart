import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:budgett_frontend/core/app_spacing.dart';
import 'package:budgett_frontend/core/app_text.dart';
import 'package:budgett_frontend/core/parsing/expense_message_parser.dart';
import 'package:budgett_frontend/core/parsing/issuer_registry.dart';
import 'package:budgett_frontend/core/parsing/message_kind.dart';
import 'package:budgett_frontend/core/parsing/preauth_merchants.dart';
import 'package:budgett_frontend/core/parsing/text_normalizer.dart';
import 'package:budgett_frontend/core/utils/error_messages.dart';
import 'package:budgett_frontend/core/utils/maps_link.dart';
import 'package:budgett_frontend/data/models/account_model.dart';
import 'package:budgett_frontend/data/models/bank_model.dart';
import 'package:budgett_frontend/data/models/captured_message_model.dart';
import 'package:budgett_frontend/data/models/fx_rate_model.dart';
import 'package:budgett_frontend/data/models/category_model.dart';
import 'package:budgett_frontend/data/models/merchant_alias_model.dart';
import 'package:budgett_frontend/data/repositories/bank_repository.dart';
import 'package:budgett_frontend/presentation/providers/finance_provider.dart';
import 'package:budgett_frontend/presentation/providers/fx_rate_provider.dart';
import 'package:budgett_frontend/presentation/providers/message_capture_provider.dart';
import 'package:budgett_frontend/presentation/utils/currency_formatter.dart';
import 'package:budgett_frontend/presentation/widgets/form_fields.dart';
import 'package:budgett_frontend/presentation/widgets/installments_section.dart';
import 'package:budgett_frontend/presentation/widgets/maps_link.dart';
import '../../core/utils/date_format.dart';

/// Confirms one captured message — and, more importantly, teaches the pipeline
/// what to do with the next one like it.
///
/// The three "Remember" switches at the bottom are the whole point: a merchant
/// confirmed once here becomes a `merchant_aliases` row, and the next message
/// from that merchant is recorded without ever reaching this screen.
/// Sentinel for the Type dropdown. Not a `transactions.type` value: a card
/// payment is written by [FinanceRepository.payCreditCard], which posts
/// both legs itself.
const _kCardPayment = 'card_payment';

/// Sentinel for the Type dropdown: income with `movement_type='reimbursement'`.
/// It is filed against the EXPENSE category it pays back, so it offsets that
/// category's spend instead of counting as income — see AddTransactionDialog.
const _kReimbursement = 'reimbursement';

class ReviewCaptureSheet extends ConsumerStatefulWidget {
  final CapturedMessage message;

  const ReviewCaptureSheet({super.key, required this.message});

  @override
  ConsumerState<ReviewCaptureSheet> createState() =>
      _ReviewCaptureSheetState();
}

class _ReviewCaptureSheetState extends ConsumerState<ReviewCaptureSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _amountController;
  late final TextEditingController _nameController;
  late final TextEditingController _descriptionController;

  late String _type;
  late String _currency;
  late DateTime _occurredAt;

  String? _accountId;
  String? _targetAccountId;
  /// The card being paid down, when this message is a card payment.
  String? _cardAccountId;
  String? _categorySelection; // category id OR sub-category id
  String? _expenseGroupId;

  bool _rememberName = true;
  /// Off by default for merchants that authorise before they settle —
  /// see [chargesInAdvance]. Set in initState, once the merchant is known.
  late bool _autoPostNext;
  bool _rememberCard = true;
  bool _showRawMessage = false;
  bool _saving = false;
  /// Whether the merchant's recording currency has been applied yet. It
  /// waits on the aliases, the account and the TRM, so it runs from build.
  bool _currencySeeded = false;

  /// Card purchases the bank deferred ("compra a N cuotas") are recorded as
  /// an installment purchase instead of one charge.
  final _installments = InstallmentOptions();

  CapturedMessage get _message => widget.message;

  Account? _accountById(String? id) => id == null
      ? null
      : _flatten(ref.read(accountsProvider).valueOrNull ?? const [])
          .where((a) => a.id == id)
          .firstOrNull;

  /// Installments only apply to a plain expense on a credit card.
  bool get _canPayInInstallments =>
      _type == 'expense' && _accountById(_accountId)?.type == 'credit_card';

  bool get _paysInInstallments =>
      _installments.enabled && _canPayInInstallments;

  /// Alias key for this merchant. Null when the parser found no merchant, in
  /// which case there is nothing stable to remember the rule against.
  String? get _merchantKey => _message.merchantRaw == null
      ? null
      : normalizeMerchant(_message.merchantRaw!);

  @override
  void initState() {
    super.initState();
    _autoPostNext = !chargesInAdvance(_merchantKey);
    _amountController = TextEditingController(
      text: _message.amount == null
          ? ''
          : CurrencyFormatter.format(
              _message.amount!,
              currency: _message.currency ?? 'COP',
              includeSymbol: false,
            ),
    );
    _nameController = TextEditingController(text: _message.headline);
    // Starts empty: blank means 'same as the merchant', so the field only
    // carries something when this purchase genuinely needs its own name.
    _descriptionController = TextEditingController();
    // The "Remember" subtitles quote the name, so they have to follow typing.
    _nameController.addListener(_onNameChanged);
    _type = switch (_message.kind) {
      MessageKind.payment => _kCardPayment,
      MessageKind.refund => _kReimbursement,
      final kind => kind?.transactionType ?? 'expense',
    };
    _currency = _message.currency ?? 'COP';
    _occurredAt = _message.occurredAt;
  }

  @override
  void dispose() {
    _amountController.dispose();
    _nameController.removeListener(_onNameChanged);
    _nameController.dispose();
    _descriptionController.dispose();
    _installments.dispose();
    super.dispose();
  }

  void _onNameChanged() {
    if (mounted) setState(() {});
  }

  List<Account> _flatten(List<Account> accounts) => [
        for (final account in accounts) ...[account, ...account.pockets]
      ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accountsAsync = ref.watch(accountsProvider);
    final categoriesAsync = ref.watch(categoriesProvider);
    final expenseGroupsAsync = ref.watch(expenseGroupsProvider);
    // Watched, not read: the account seed below needs these resolved, and a
    // `read` would hand back an empty value on the first build and never fill
    // the field once the fetch landed.
    ref.watch(captureCardMappingsProvider);
    ref.watch(merchantAliasesProvider);
    // Kept alive (it auto-disposes) so the COP/USD toggle has a rate to hand.
    final fxRate = ref.watch(fxRateProvider);

    // Seed the account once the list is available: the alias, the card map or
    // the source default may already have picked one during ingestion.
    final accounts = accountsAsync.valueOrNull ?? const <Account>[];
    _accountId ??= _seedAccountId(_flatten(accounts));
    _seedCurrency(_flatten(accounts), fxRate);

    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Row(
        children: [
          Icon(
            _message.channel == 'sms' ? Icons.sms_outlined : Icons.notifications_outlined,
            size: 20,
          ),
          const SizedBox(width: kSpaceLg),
          const Expanded(child: Text('Review captured expense')),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildProvenance(theme),
              if (_message.error != null) ...[
                kGapXl,
                _buildWarning(theme, _message.error!),
              ],
              kGapXl,

              // ── amount + currency ──
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _amountController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [
                        CurrencyInputFormatter(currency: _currency),
                      ],
                      decoration: InputDecoration(
                        labelText: 'Amount',
                        prefixText: CurrencyFormatter.prefixFor(_currency),
                        border: const OutlineInputBorder(),
                      ),
                      // The installment preview is computed from it.
                      onChanged: (_) {
                        if (_installments.enabled) setState(() {});
                      },
                      validator: (value) {
                        final parsed = CurrencyFormatter.parse(
                            value ?? '', currency: _currency);
                        if (parsed <= 0) return 'Enter an amount';
                        return null;
                      },
                    ),
                  ),
                  const SizedBox(width: kSpaceLg),
                  // Fixed width rather than a flex factor: a flex share of a
                  // phone-width dialog is narrower than the dropdown's own
                  // arrow plus label, which overflows.
                  SizedBox(
                    width: 104,
                    child: DropdownButtonFormField<String>(
                      value: _currency,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Currency',
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(value: 'COP', child: Text('COP')),
                        DropdownMenuItem(value: 'USD', child: Text('USD')),
                      ],
                      onChanged: (value) {
                        if (value == null || value == _currency) return;
                        convertAmountOnCurrencyToggle(
                          context,
                          _amountController,
                          from: _currency,
                          to: value,
                          usdCop: ref.read(fxRateProvider).valueOrNull?.rate,
                        );
                        setState(() => _currency = value);
                      },
                    ),
                  ),
                ],
              ),
              kGapXl,

              // ── the merchant: stable, and what the alias is taught ──
              TextFormField(
                controller: _nameController,
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(
                  labelText: 'Merchant',
                  helperText: _merchantKey == null
                      ? 'No merchant found in the message'
                      : 'Bank sent: ${_message.merchantRaw}',
                  helperMaxLines: 2,
                  border: const OutlineInputBorder(),
                ),
                validator: (value) => (value == null || value.trim().isEmpty)
                    ? 'Enter a merchant'
                    : null,
              ),
              kGapXl,

              // ── what this one purchase was for: never taught ──
              TextFormField(
                controller: _descriptionController,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(
                  labelText: 'Description (optional)',
                  hintText: _nameController.text.trim(),
                  helperText: 'Just this expense — the merchant stays as above',
                  helperMaxLines: 2,
                  border: const OutlineInputBorder(),
                ),
              ),
              kGapXl,

              DropdownButtonFormField<String>(
                value: _type,
                decoration: const InputDecoration(
                  labelText: 'Type',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(value: 'expense', child: Text('Expense')),
                  DropdownMenuItem(value: 'income', child: Text('Income')),
                  DropdownMenuItem(
                      value: _kReimbursement, child: Text('Reimbursement')),
                  DropdownMenuItem(value: 'transfer', child: Text('Transfer')),
                  // Not a plain transfer: paying a card down has two legs and
                  // its own billing-cycle bookkeeping, so it goes through
                  // FinanceRepository.payCreditCard rather than a single row.
                  DropdownMenuItem(
                      value: _kCardPayment, child: Text('Credit card payment')),
                ],
                onChanged: (value) {
                  if (value == null) return;
                  setState(() {
                    _type = value;
                    _categorySelection = null;
                    _installments.enabled = false;
                    if (value != 'transfer') _targetAccountId = null;
                    if (value != _kCardPayment) _cardAccountId = null;
                  });
                },
              ),
              kGapXl,

              accountsAsync.when(
                data: (data) => DropdownButtonFormField<String>(
                  value: _accountId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Account',
                    border: OutlineInputBorder(),
                  ),
                  items: _accountItems(_flatten(data)),
                  onChanged: (value) => setState(() {
                    _accountId = value;
                    _installments.enabled = false;
                  }),
                  validator: (value) =>
                      value == null ? 'Select an account' : null,
                ),
                loading: () => const LinearProgressIndicator(),
                error: (e, _) =>
                    Text(friendlyError(e, action: 'load accounts')),
              ),

              if (_type == _kCardPayment) ...[
                kGapXl,
                accountsAsync.when(
                  data: (data) => DropdownButtonFormField<String>(
                    value: _cardAccountId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Card being paid',
                      helperText: 'The money leaves the account above',
                      border: OutlineInputBorder(),
                    ),
                    items: _accountItems(
                      _flatten(data)
                          .where((a) => a.type == 'credit_card')
                          .toList(),
                      excludeId: _accountId,
                    ),
                    onChanged: (value) =>
                        setState(() => _cardAccountId = value),
                    validator: (value) =>
                        value == null ? 'Select the card' : null,
                  ),
                  loading: () => const LinearProgressIndicator(),
                  error: (e, _) =>
                      Text(friendlyError(e, action: 'load accounts')),
                ),
              ],

              if (_type == 'transfer') ...[
                kGapXl,
                accountsAsync.when(
                  data: (data) => DropdownButtonFormField<String>(
                    value: _targetAccountId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Destination account',
                      border: OutlineInputBorder(),
                    ),
                    items: _accountItems(_flatten(data), excludeId: _accountId),
                    onChanged: (value) =>
                        setState(() => _targetAccountId = value),
                    validator: (value) =>
                        value == null ? 'Select the destination' : null,
                  ),
                  loading: () => const LinearProgressIndicator(),
                  error: (e, _) =>
                      Text(friendlyError(e, action: 'load accounts')),
                ),
              ],

              if (_type != 'transfer' && _type != _kCardPayment) ...[
                kGapXl,
                categoriesAsync.when(
                  data: (categories) => DropdownButtonFormField<String>(
                    value: _categorySelection,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: _type == _kReimbursement
                          ? 'Category being reimbursed'
                          : 'Category',
                      helperText: _type == _kReimbursement
                          ? 'Offsets this expense category instead of '
                              'counting as income'
                          : null,
                      helperMaxLines: 2,
                      border: const OutlineInputBorder(),
                    ),
                    items: _categoryItems(categories),
                    onChanged: (value) =>
                        setState(() => _categorySelection = value),
                    // Without the category a reimbursement offsets nothing.
                    validator: (value) =>
                        _type == _kReimbursement && value == null
                            ? 'Select the category being reimbursed'
                            : null,
                  ),
                  loading: () => const LinearProgressIndicator(),
                  error: (e, _) =>
                      Text(friendlyError(e, action: 'load categories')),
                ),
              ],

              kGapXl,
              expenseGroupsAsync.when(
                data: (groups) => DropdownButtonFormField<String?>(
                  value: _expenseGroupId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Expense group (optional)',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('None', style: AppText.subtitle),
                    ),
                    ...groups.map((group) => DropdownMenuItem<String?>(
                          value: group.id,
                          child: Text(group.name,
                              style: AppText.subtitle,
                              overflow: TextOverflow.fade),
                        )),
                  ],
                  onChanged: (value) =>
                      setState(() => _expenseGroupId = value),
                ),
                loading: () => const SizedBox.shrink(),
                error: (_, __) => const SizedBox.shrink(),
              ),

              kGapXl,
              _buildWhenAndWhere(theme),

              if (_canPayInInstallments) ...[
                kGapLg,
                InstallmentsSection(
                  options: _installments,
                  account: _accountById(_accountId),
                  amount: CurrencyFormatter.parse(_amountController.text,
                      currency: _currency),
                  currency: _currency,
                  purchaseDate: _occurredAt,
                  onChanged: () => setState(() {}),
                  toggleSubtitle: 'For a purchase the bank deferred',
                ),
              ],

              kGapXl,
              const Divider(),
              _buildMemorySection(theme, _flatten(accounts)),
            ],
          ),
        ),
      ),
      actionsOverflowDirection: VerticalDirection.down,
      // Three buttons do not fit on one line at phone width.
      actionsOverflowButtonSpacing: kSpaceSm,
      actions: [
        TextButton(
          onPressed: _saving ? null : () => _dismiss(),
          child: const Text('Dismiss'),
        ),
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }

  /// Where the message came from and how sure the parser was — shown up front
  /// so the user can judge the suggestion before trusting it.
  Widget _buildProvenance(ThemeData theme) {
    final sources = ref.watch(captureSourcesProvider).valueOrNull ?? const [];
    final source =
        sources.where((s) => s.id == _message.sourceId).firstOrNull;
    final sourceName = source?.effectiveName ?? _message.sourceKey;

    final issuer = issuerDisplayName(_message.issuerKey);
    final confidence = _message.confidence;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: kSpaceMd,
          runSpacing: kSpaceSm,
          children: [
            _chip(theme, Icons.apps, sourceName),
            if (issuer.isNotEmpty) _chip(theme, Icons.account_balance, issuer),
            if (_message.cardLast4 != null)
              _chip(theme, Icons.credit_card, '•${_message.cardLast4}'),
            if (confidence != null)
              _chip(theme, Icons.insights,
                  '${(confidence * 100).round()}% match'),
          ],
        ),
        kGapLg,
        InkWell(
          onTap: () => setState(() => _showRawMessage = !_showRawMessage),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: kSpaceSm),
            child: Row(
              children: [
                Icon(
                  _showRawMessage ? Icons.expand_less : Icons.expand_more,
                  size: 18,
                ),
                const SizedBox(width: kSpaceSm),
                Text('Original message',
                    style: theme.textTheme.labelMedium),
              ],
            ),
          ),
        ),
        if (_showRawMessage)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(kSpaceLg),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              [
                if (_message.title != null && _message.title!.isNotEmpty)
                  _message.title!,
                _message.body,
              ].join('\n'),
              style: theme.textTheme.bodySmall,
            ),
          ),
      ],
    );
  }

  Widget _chip(ThemeData theme, IconData icon, String label) => Container(
        padding: const EdgeInsets.symmetric(horizontal: kSpaceLg, vertical: kSpaceSm),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(width: kSpaceSm),
            Text(label, style: AppText.badge),
          ],
        ),
      );

  Widget _buildWarning(ThemeData theme, String text) => Container(
        padding: const EdgeInsets.all(kSpaceXl),
        decoration: BoxDecoration(
          color: theme.colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(Icons.warning_amber_rounded,
                size: 18, color: theme.colorScheme.onErrorContainer),
            const SizedBox(width: kSpaceLg),
            Expanded(
              child: Text(
                text,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      );

  /// The time and place of the payment, both captured at the moment the bank
  /// message arrived.
  Widget _buildWhenAndWhere(ThemeData theme) {
    final dateLabel = formatDateTime(_occurredAt);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OutlinedButton.icon(
          onPressed: _pickDateTime,
          icon: const Icon(Icons.schedule, size: 18),
          label: Align(
            alignment: Alignment.centerLeft,
            child: Text(dateLabel, style: AppText.subtitle),
          ),
        ),
        if (_message.hasLocation) ...[
          kGapLg,
          _buildLocationLink(theme),
        ],
      ],
    );
  }

  /// The place as a link to Maps, pinned on the measured coordinates — the
  /// address is only the geocoder's nearest guess, so the pin is how to check
  /// it. The radius says how far off the fix itself may be.
  Widget _buildLocationLink(ThemeData theme) {
    final lat = _message.latitude!;
    final lng = _message.longitude!;
    final label = _message.locationLabel ??
        '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';
    final radius = accuracyLabel(_message.locationAccuracyM);
    final link = theme.colorScheme.primary;

    return MapsLink(
      latitude: lat,
      longitude: lng,
      borderRadius: BorderRadius.circular(kSpaceSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: kSpaceSm),
        child: Row(
          children: [
            Icon(Icons.place_outlined, size: 16, color: link),
            const SizedBox(width: kSpaceLg),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(
                    text: label,
                    style: TextStyle(
                      color: link,
                      decoration: TextDecoration.underline,
                      decorationColor: link,
                    ),
                  ),
                  if (radius != null)
                    TextSpan(
                      text: '  $radius',
                      style: TextStyle(
                          color: theme.colorScheme.onSurfaceVariant),
                    ),
                ]),
                style: theme.textTheme.bodySmall,
              ),
            ),
            const SizedBox(width: kSpaceSm),
            Icon(Icons.open_in_new, size: 14, color: link),
          ],
        ),
      ),
    );
  }

  /// The learning controls. Each one writes a rule that removes a decision
  /// from every future message of the same shape.
  Widget _buildMemorySection(ThemeData theme, List<Account> accounts) {
    final key = _merchantKey;
    final name = _nameController.text.trim();
    final accountName = accounts
        .where((a) => a.id == _accountId)
        .map((a) => a.name)
        .firstOrNull;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: kSpaceLg, bottom: kSpaceSm),
          child: Text('Remember for next time',
              style: theme.textTheme.labelLarge),
        ),
        SwitchListTile(
          value: key != null && _rememberName,
          onChanged: key == null
              ? null
              : (value) => setState(() => _rememberName = value),
          title: const Text('Save this name and category',
              style: AppText.subtitle),
          subtitle: Text(
            key == null
                ? 'Needs a merchant in the message'
                : 'Messages for "$key" will be named '
                    '"${name.isEmpty ? '…' : name}"'
                    '${_currency == 'USD' ? ' and recorded in USD' : ''}',
            style: AppText.caption,
          ),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        SwitchListTile(
          value: key != null && _rememberName && _autoPostNext,
          onChanged: (key == null || !_rememberName)
              ? null
              : (value) => setState(() => _autoPostNext = value),
          title: const Text('Record future ones automatically',
              style: AppText.subtitle),
          subtitle: Text(
            preauthReason(key) ??
                'Skips this review when the next message matches',
            style: AppText.caption,
          ),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        if (_message.cardLast4 != null)
          SwitchListTile(
            value: _accountId != null && _rememberCard,
            onChanged: _accountId == null
                ? null
                : (value) => setState(() => _rememberCard = value),
            title: Text('Link card •${_message.cardLast4} to this account',
                style: AppText.subtitle),
            subtitle: Text(
              accountName == null
                  ? 'Select an account first'
                  : 'Future messages for •${_message.cardLast4} use $accountName',
              style: AppText.caption,
            ),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
      ],
    );
  }

  /// Switches to USD, converting the amount, when this merchant is recorded
  /// in dollars — the same rule ingestion applies to auto-posted captures, so
  /// a reviewed one is not filed differently.
  void _seedCurrency(List<Account> accounts, AsyncValue<FxRate?> fxRate) {
    if (_currencySeeded) return;
    final aliases = ref.read(merchantAliasesProvider).valueOrNull;
    if (aliases == null || fxRate.isLoading || _accountId == null) return;
    _currencySeeded = true;

    final alias = MerchantAlias.bestMatch(aliases, _merchantKey);
    final account = accounts.where((a) => a.id == _accountId).firstOrNull;
    final usdCop = fxRate.valueOrNull?.rate;
    // Without a rate the peso amount stays as sent; clearing it on open would
    // lose the one figure the message gave.
    if (alias == null ||
        !alias.recordsInUsd ||
        account?.type != 'credit_card' ||
        _currency != 'COP' ||
        usdCop == null) {
      return;
    }
    // Writing the controller notifies the field, which cannot rebuild while
    // this build is still running.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _currency != 'COP') return;
      convertAmountOnCurrencyToggle(
        context,
        _amountController,
        from: 'COP',
        to: 'USD',
        usdCop: usdCop,
      );
      setState(() => _currency = 'USD');
    });
  }

  /// Pre-fills the account, in the same order the ingest pipeline resolves it
  /// (`CaptureIngestService._resolveAccount`): the merchant's own rule, then
  /// the card, then the source's default.
  ///
  /// The card step is what makes the account stick across shops — a message
  /// from a card that has been identified once should never ask again, no
  /// matter which merchant it names.
  String? _seedAccountId(List<Account> accounts) {
    bool known(String? id) => id != null && accounts.any((a) => a.id == id);

    final aliases = ref.read(merchantAliasesProvider).valueOrNull;
    if (aliases != null) {
      final alias = MerchantAlias.bestMatch(aliases, _merchantKey);
      if (known(alias?.accountId)) return alias!.accountId;
    }

    final last4 = _message.cardLast4;
    if (last4 != null) {
      final cardMap =
          ref.read(captureCardMappingsProvider).valueOrNull ?? const {};
      // This bank's card first, then one taught for any bank, then the card's
      // digits alone — the same card arrives from sources that each resolve to
      // a different issuer, so requiring a match dropped the mapping.
      for (final key in [
        '${_message.issuerKey ?? ''}|$last4',
        '|$last4',
        last4,
      ]) {
        if (known(cardMap[key])) return cardMap[key];
      }
    }

    final sources = ref.read(captureSourcesProvider).valueOrNull ?? const [];
    final defaultAccount = sources
        .where((s) => s.id == _message.sourceId)
        .firstOrNull
        ?.defaultAccountId;
    if (defaultAccount != null &&
        accounts.any((a) => a.id == defaultAccount)) {
      return defaultAccount;
    }
    return null;
  }

  List<DropdownMenuItem<String>> _accountItems(List<Account> accounts,
      {String? excludeId}) {
    return accounts
        .where((account) => account.id != excludeId)
        .map((account) => DropdownMenuItem(
              value: account.id,
              child: Text(
                account.isPocket ? '  ↳ ${account.name}' : account.name,
                style: AppText.subtitle,
                overflow: TextOverflow.fade,
              ),
            ))
        .toList();
  }

  /// Mirrors `AddTransactionDialog`: sub-categories are offered as
  /// "Parent > Child" entries carrying the sub-category id as the value.
  /// A reimbursement lists expense categories, like any expense.
  List<DropdownMenuItem<String>> _categoryItems(List<Category> categories) {
    final wanted = _type == 'income' ? 'income' : 'expense';
    final items = <DropdownMenuItem<String>>[];
    for (final category in categories) {
      if (category.type != wanted) continue;
      final subs = category.subCategories;
      if (subs != null && subs.isNotEmpty) {
        for (final sub in subs) {
          items.add(DropdownMenuItem(
            value: sub.id,
            child: Text('${category.name} > ${sub.name}',
                style: AppText.subtitle,
                overflow: TextOverflow.fade),
          ));
        }
      } else {
        items.add(DropdownMenuItem(
          value: category.id,
          child: Text(category.name,
              style: AppText.subtitle,
              overflow: TextOverflow.fade),
        ));
      }
    }
    return items;
  }

  /// Resolves the dropdown selection back into (category, sub-category).
  ({String? categoryId, String? subCategoryId}) _resolveCategory() {
    final selection = _categorySelection;
    if (selection == null) return (categoryId: null, subCategoryId: null);
    final categories = ref.read(categoriesProvider).valueOrNull ?? const [];
    for (final category in categories) {
      if (category.id == selection) {
        return (categoryId: category.id, subCategoryId: null);
      }
      final subs = category.subCategories;
      if (subs == null) continue;
      for (final sub in subs) {
        if (sub.id == selection) {
          return (categoryId: category.id, subCategoryId: sub.id);
        }
      }
    }
    return (categoryId: null, subCategoryId: null);
  }

  Future<void> _pickDateTime() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _occurredAt,
      firstDate: DateTime(_occurredAt.year - 2),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurredAt),
    );
    if (!mounted) return;
    setState(() {
      _occurredAt = DateTime(
        date.year,
        date.month,
        date.day,
        time?.hour ?? _occurredAt.hour,
        time?.minute ?? _occurredAt.minute,
      );
    });
  }

  Future<void> _dismiss() async {
    setState(() => _saving = true);
    try {
      await ref
          .read(messageCaptureRepositoryProvider)
          .updateCapture(_message.id, {'status': 'dismissed'});
      ref.invalidate(pendingCapturesProvider);
      ref.invalidate(captureHistoryProvider);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyError(e, action: 'dismiss message'))),
      );
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);

    final repository = ref.read(messageCaptureRepositoryProvider);
    final name = _nameController.text.trim();
    final amount =
        CurrencyFormatter.parse(_amountController.text, currency: _currency);
    final category = _resolveCategory();
    final key = _merchantKey;

    try {
      // 1. Write the memory first, so the rule survives even if the posting
      //    fails and the user retries.
      MerchantAlias? savedAlias;
      if (key != null &&
          key.isNotEmpty &&
          _rememberName &&
          _type != _kCardPayment) {
        savedAlias = await repository.upsertAlias(
          pattern: key,
          displayName: name,
          categoryId: category.categoryId,
          subCategoryId: category.subCategoryId,
          expenseGroupId: _expenseGroupId,
          accountId: _accountId,
          // The alias is replayed onto this merchant's later PURCHASES, and an
          // expense tagged 'reimbursement' would drop out of every total.
          movementType: _type == _kReimbursement
              ? null
              : _kindForType().movementType,
          recordInUsd: _currency == 'USD',
          autoPost: _autoPostNext,
        );
      }
      if (_message.cardLast4 != null && _accountId != null && _rememberCard) {
        await repository.upsertCardMapping(
          issuerKey: _message.issuerKey,
          last4: _message.cardLast4!,
          accountId: _accountId!,
        );
      }

      // 2a. A card payment is not a movement with a merchant: it moves money
      //     between two of the user's own accounts and has to clear the card's
      //     balance. FinanceRepository.payCreditCard writes both legs and the
      //     billing-cycle fields, so it owns this path.
      if (_type == _kCardPayment) {
        await ref.read(financeRepositoryProvider).payCreditCard(
              sourceAccountId: _accountId!,
              cardAccountId: _cardAccountId!,
              settleAmount: amount,
              debtCurrency: _currency,
              debitAmount: amount,
              sourceCurrency: _currency,
              date: _occurredAt,
              notes: 'From ${_message.headline} · captured',
            );

        await repository.updateCapture(_message.id, {
          'status': 'posted',
          'merchant_display': name,
          'amount': amount,
          'currency': _currency,
          'occurred_at': _occurredAt.toUtc().toIso8601String(),
          'kind': MessageKind.payment.wireName,
          'error': null,
        });

        ref.invalidate(pendingCapturesProvider);
        ref.invalidate(captureHistoryProvider);
        ref.invalidate(recentTransactionsProvider);
        ref.invalidate(accountsProvider);

        if (!mounted) return;
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Card payment recorded')),
        );
        return;
      }

      // 2b. Post the transaction through the same path the automatic flow
      //     uses, so a confirmed expense is shaped identically to an
      //     auto-posted one.
      final parsed = ParsedMessage(
        status: ParseStatus.parsed,
        kind: _kindForType(),
        issuerKey: _message.issuerKey,
        amount: amount,
        currency: _currency,
        merchantRaw: _message.merchantRaw,
        merchantKey: key,
        cardLast4: _message.cardLast4,
        occurredAt: _occurredAt,
        confidence: _message.confidence ?? 1.0,
      );

      final accounts = ref.read(accountsProvider).valueOrNull ?? const [];
      // Awaited rather than read: the billing cycle of a card purchase
      // depends on the bank, and the list may not have landed yet.
      final List<Bank> banks = await ref.read(banksFutureProvider.future);

      final service = ref.read(captureIngestServiceProvider);
      final card = _accountById(_accountId);
      final cardRules = card?.creditCardRules;
      if (_paysInInstallments && cardRules == null) {
        throw Exception('This card has no billing rules configured, so it '
            'cannot be split into installments.');
      }
      final bank = cardRules == null
          ? null
          : banks.where((b) => b.id == cardRules.bankId).firstOrNull ??
              Bank(id: '0', name: 'Unknown', code: 'UNK');

      final transactionId = _paysInInstallments
          ? await service.postInstallmentPurchase(
              message: _message,
              parsed: parsed,
              account: card!,
              bank: bank!,
              merchantDisplay: name,
              description: _descriptionController.text,
              categoryId: category.categoryId,
              subCategoryId: category.subCategoryId,
              expenseGroupId: _expenseGroupId,
              movementType: _kindForType().movementType,
              numCuotas: _installments.numCuotas,
              hasInterest: !_installments.interestFree,
              interestRate: _installments.monthlyRate,
            )
          : await service.postTransaction(
                message: _message,
                parsed: parsed,
                accountId: _accountId!,
                merchantDisplay: name,
                description: _descriptionController.text,
                categoryId: category.categoryId,
                subCategoryId: category.subCategoryId,
                expenseGroupId: _expenseGroupId,
                movementType: _kindForType().movementType,
                targetAccountId: _targetAccountId,
                accountsById: {
                  for (final account in _flatten(accounts)) account.id: account
                },
                banksById: {for (final bank in banks) bank.id: bank},
              );

      await repository.updateCapture(_message.id, {
        'status': 'posted',
        'transaction_id': transactionId,
        'merchant_display': name,
        'amount': amount,
        'currency': _currency,
        'occurred_at': _occurredAt.toUtc().toIso8601String(),
        'error': null,
      });

      ref.invalidate(pendingCapturesProvider);
      ref.invalidate(captureHistoryProvider);
      ref.invalidate(merchantAliasesProvider);
      ref.invalidate(captureCardMappingsProvider);
      ref.invalidate(recentTransactionsProvider);
      ref.invalidate(accountsProvider);

      // Offered before this dialog closes, so it still owns a live context.
      // The rule just taught would have handled the other messages from this
      // same shop, but they were captured before it existed — without this the
      // same merchant has to be answered once per message.
      var extra = 0;
      if (savedAlias != null && key != null && key.isNotEmpty) {
        extra = await _offerSiblings(key, savedAlias);
      }

      if (!mounted) return;
      Navigator.of(context).pop();
      final what = _paysInInstallments
          ? '$name in ${_installments.numCuotas} installments'
          : name;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(extra > 0 ? 'Recorded $what and $extra more'
                                : 'Recorded $what'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyError(e, action: 'record expense'))),
      );
    }
  }

  /// Asks whether to settle the other pending messages from this merchant,
  /// and returns how many were recorded.
  ///
  /// Each sibling keeps its own amount, time and place; only the
  /// classification is shared. Anything the rule cannot answer is left
  /// pending rather than guessed at.
  Future<int> _offerSiblings(String merchantKey, MerchantAlias alias) async {
    final service = ref.read(captureIngestServiceProvider);

    final int waiting;
    try {
      waiting = await service.countPendingForMerchant(merchantKey, _message.id);
    } catch (_) {
      return 0;
    }
    if (waiting == 0 || !mounted) return 0;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$waiting more from ${alias.displayName}'),
        content: Text(waiting == 1
            ? 'One more message from this merchant is waiting. Record it the '
                'same way?'
            : '$waiting more messages from this merchant are waiting. Record '
                'them the same way?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Record them'),
          ),
        ],
      ),
    );
    if (confirmed != true) return 0;

    try {
      final applied = await service.applyAliasToPending(
        merchantKey: merchantKey,
        alias: alias,
        excludeCaptureId: _message.id,
        accounts: ref.read(accountsProvider).valueOrNull ?? const [],
        banks: ref.read(banksFutureProvider).valueOrNull ?? const [],
      );
      ref.invalidate(captureHistoryProvider);
      return applied;
    } catch (e) {
      debugPrint('Could not apply the rule to the other messages: $e');
      return 0;
    }
  }

  /// The kind to record, with the Type dropdown as the authority.
  ///
  /// The parser's guess is only kept when it already agrees with the selected
  /// type — otherwise switching an income message to "Expense" would post an
  /// income row, because `transactionType` comes off the kind.
  MessageKind _kindForType() {
    // Refund is the kind whose movement type is 'reimbursement'.
    if (_type == _kReimbursement) return MessageKind.refund;
    final guess = _message.kind;
    // A refund switched to plain "Income" must not stay a reimbursement.
    if (guess != null &&
        guess != MessageKind.refund &&
        guess.transactionType == _type) {
      return guess;
    }
    return switch (_type) {
      'income' => MessageKind.transferIn,
      'transfer' => MessageKind.payment,
      _ => MessageKind.purchase,
    };
  }
}
