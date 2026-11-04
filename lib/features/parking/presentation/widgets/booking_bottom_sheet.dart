import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../../core/di/injection_container.dart';
import '../../../../core/errors/error_sanitizer.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/usecases/usecase.dart';
import '../../../../core/utils/user_helpers.dart';
import '../../../booking/presentation/bloc/booking_bloc.dart';
import '../../../booking/presentation/bloc/booking_event.dart';
import '../../../booking/presentation/bloc/booking_state.dart';
import '../../../payment/domain/usecases/process_payment_usecase.dart';
import '../../../vehicles/domain/entities/vehicle.dart';
import '../../../vehicles/presentation/bloc/vehicle_bloc.dart';
import '../../../vehicles/presentation/bloc/vehicle_state.dart';
import '../../../wallet/domain/usecases/get_wallet_usecase.dart';
import '../../../wallet/domain/usecases/pay_with_wallet_usecase.dart';
import '../../domain/entities/parking_location.dart';
import '../../domain/entities/parking_slot.dart';

enum BookingPaymentMethod {
  wallet,
  card,
  cash,
}

class BookingBottomSheet extends StatefulWidget {
  final ParkingSlot spot;
  final ParkingLocation location;
  final VoidCallback onBookingSuccess;

  const BookingBottomSheet({
    super.key,
    required this.spot,
    required this.location,
    required this.onBookingSuccess,
  });

  @override
  State<BookingBottomSheet> createState() => _BookingBottomSheetState();
}

class _BookingBottomSheetState extends State<BookingBottomSheet> {
  int _durationHours = 2;
  Vehicle? _selectedVehicle;
  final _plateController = TextEditingController();
  bool _useManualPlate = false;

  // Date and Time state
  DateTime _selectedDate = DateTime.now();
  TimeOfDay _selectedTime = TimeOfDay.now();
  bool _isStartTimeNow = true;

  bool _isPaying = false;

  BookingPaymentMethod? _selectedPaymentMethod;
  int? _walletBalance;
  bool _isLoadingWallet = true;

  @override
  void initState() {
    super.initState();
    _loadWalletBalance();
  }

  @override
  void dispose() {
    _plateController.dispose();
    super.dispose();
  }

  double get _bookingFee => widget.location.pricePerHour * _durationHours;

  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  String _formatDate(DateTime date) {
    final now = DateTime.now();
    if (_isSameDay(date, now)) {
      return 'Today';
    } else if (_isSameDay(date, now.add(const Duration(days: 1)))) {
      return 'Tomorrow';
    }
    return '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';
  }

  String _formatTimeOfDay(TimeOfDay time) {
    final hour = time.hourOfPeriod == 0 ? 12 : time.hourOfPeriod;
    final minute = time.minute.toString().padLeft(2, '0');
    final period = time.period == DayPeriod.am ? 'AM' : 'PM';
    return '$hour:$minute $period';
  }

  DateTime get _startDateTime {
    if (_isStartTimeNow && _isSameDay(_selectedDate, DateTime.now())) {
      return DateTime.now();
    }
    return DateTime(
      _selectedDate.year,
      _selectedDate.month,
      _selectedDate.day,
      _selectedTime.hour,
      _selectedTime.minute,
    );
  }

  DateTime get _endDateTime =>
      _startDateTime.add(Duration(hours: _durationHours));

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: now,
      lastDate: now.add(const Duration(days: 60)),
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.dark(
              primary: AppColors.primary,
              onPrimary: Colors.black,
              surface: AppColors.cardDark,
              onSurface: AppColors.textPrimary,
            ),
          ),
          child: child!,
        );
      },
    );

    if (picked != null) {
      setState(() {
        _selectedDate = picked;
        if (!_isSameDay(picked, now) && _isStartTimeNow) {
          _isStartTimeNow = false;
          _selectedTime = const TimeOfDay(hour: 9, minute: 0);
        }
      });
    }
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: _selectedTime,
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.dark(
              primary: AppColors.primary,
              onPrimary: Colors.black,
              surface: AppColors.cardDark,
              onSurface: AppColors.textPrimary,
            ),
          ),
          child: child!,
        );
      },
    );

    if (picked != null) {
      setState(() {
        _selectedTime = picked;
        _isStartTimeNow = false;
      });
    }
  }

  Future<void> _loadWalletBalance() async {
    final result = await sl<GetWalletUseCase>()(const NoParams());
    if (mounted) {
      result.fold(
        (_) => setState(() => _isLoadingWallet = false),
        (wallet) => setState(() {
          _walletBalance = wallet.balance;
          _isLoadingWallet = false;
        }),
      );
    }
  }

  Widget _buildButtonLoading(String label) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const SizedBox(
          height: 20,
          width: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: Colors.white,
          ),
        ),
        const SizedBox(width: 12),
        Text(
          label,
          style: GoogleFonts.poppins(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
      ],
    );
  }

  Future<void> _handlePaymentFlow(
    BuildContext context,
    BookingState state,
  ) async {
    final reservation = state.lastCreatedReservation;
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (reservation == null || userId == null) {
      context.read<BookingBloc>().add(ResetBookingSuccess());
      return;
    }

    final bookingBloc = context.read<BookingBloc>();
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final supabaseClient = Supabase.instance.client;
    final slotName = widget.spot.slotName;
    final onBookingSuccess = widget.onBookingSuccess;
    final bookingFee = _bookingFee;
    final paymentMethod = _selectedPaymentMethod ?? BookingPaymentMethod.card;

    setState(() {
      _isPaying = true;
    });

    if (paymentMethod == BookingPaymentMethod.wallet) {
      // 1. Pay using Wallet
      final walletResult = await sl<PayWithWalletUseCase>()(
        PayWithWalletParams(
          amount: bookingFee,
          description:
              'Parking reservation for $slotName at ${widget.location.name}',
          reservationId: reservation.id,
        ),
      );

      if (!mounted) return;

      await walletResult.fold(
        (failure) async {
          if (context.mounted) {
            ErrorSanitizer.showError(context, failure.message);
          }

          // Payment failed -> cancel reservation to release spot
          bookingBloc.add(
            CancelReservation(
              reservationId: reservation.id,
              userId: userId,
            ),
          );

          bookingBloc.add(ResetBookingSuccess());
        },
        (wallet) async {
          // Mark reservation as paid/confirmed in DB
          try {
            await supabaseClient
                .from('reservations')
                .update({'payment_status': 'paid', 'status': 'confirmed'})
                .eq('id', reservation.id);
          } catch (_) {
            try {
              await supabaseClient
                  .from('reservations')
                  .update({'payment_status': 'completed', 'status': 'confirmed'})
                  .eq('id', reservation.id);
            } catch (_) {}
          }

          bookingBloc.add(ResetBookingSuccess());

          navigator.pop();
          onBookingSuccess();
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                'Paid ${widget.location.currency} ${bookingFee.toStringAsFixed(0)} with Sentra Wallet! Booking confirmed for $slotName.',
                style: GoogleFonts.poppins(color: Colors.white),
              ),
              backgroundColor: Colors.green,
            ),
          );
        },
      );
    } else if (paymentMethod == BookingPaymentMethod.cash) {
      // 2. Pay at Location using Cash
      try {
        final dbUserId = await getUserIdFromAuth(supabaseClient, userId);
        final dbReservationId = int.tryParse(reservation.id) ?? reservation.id;

        // Mark reservation as confirmed, payment_status pending
        await supabaseClient
            .from('reservations')
            .update({'status': 'confirmed', 'payment_status': 'pending'})
            .eq('id', reservation.id);

        // Record pending cash payment
        try {
          await supabaseClient.from('payments').insert({
            'user_id': dbUserId,
            'amount': bookingFee.round(),
            'currency': 'LKR',
            'payment_method': 'cash',
            'payment_status': 'pending',
            'description':
                'Pay at location for $slotName at ${widget.location.name}',
            'reservation_id': dbReservationId,
          });
        } catch (_) {}

        // Notification
        try {
          await supabaseClient.from('notifications').insert({
            'user_id': dbUserId,
            'title': 'Booking Confirmed (Pay at Location)',
            'message':
                'Slot $slotName reserved at ${widget.location.name}. Please pay ${widget.location.currency} ${bookingFee.round()} in cash upon arrival.',
            'type': 'booking',
            'is_read': false,
          });
        } catch (_) {}

        bookingBloc.add(ResetBookingSuccess());

        navigator.pop();
        onBookingSuccess();
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Booking confirmed for $slotName! Please pay ${widget.location.currency} ${bookingFee.toStringAsFixed(0)} at the location.',
              style: GoogleFonts.poppins(color: Colors.white),
            ),
            backgroundColor: Colors.green,
          ),
        );
      } catch (e) {
        if (context.mounted) {
          ErrorSanitizer.showError(context, e.toString());
        }

        bookingBloc.add(
          CancelReservation(
            reservationId: reservation.id,
            userId: userId,
          ),
        );

        bookingBloc.add(ResetBookingSuccess());
      }
    } else {
      // 3. Pay using Card (Stripe)
      final paymentResult = await sl<ProcessPaymentUseCase>()(
        ProcessPaymentParams(
          userId: userId,
          paymentMethodId: 'stripe',
          amount: bookingFee,
          reservationId: reservation.id,
        ),
      );

      if (!mounted) return;

      await paymentResult.fold(
        (failure) async {
          if (context.mounted) {
            ErrorSanitizer.showError(context, failure.message);
          }

          // Payment failed/cancelled -> cancel reservation to release spot
          bookingBloc.add(
            CancelReservation(
              reservationId: reservation.id,
              userId: userId,
            ),
          );

          bookingBloc.add(ResetBookingSuccess());
        },
        (_) async {
          // Mark reservation as paid/confirmed in DB
          try {
            await supabaseClient
                .from('reservations')
                .update({'payment_status': 'paid', 'status': 'confirmed'})
                .eq('id', reservation.id);
          } catch (_) {
            try {
              await supabaseClient
                  .from('reservations')
                  .update({'payment_status': 'completed', 'status': 'confirmed'})
                  .eq('id', reservation.id);
            } catch (_) {}
          }

          bookingBloc.add(ResetBookingSuccess());

          navigator.pop();
          onBookingSuccess();
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                'Payment successful. Booking confirmed for $slotName!',
                style: GoogleFonts.poppins(color: Colors.white),
              ),
              backgroundColor: Colors.green,
            ),
          );
        },
      );
    }

    if (context.mounted) {
      setState(() {
        _isPaying = false;
      });
    }
  }

  void _onConfirmBookingPressed(BuildContext context) {
    FocusScope.of(context).unfocus();
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (userId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Please login to book a parking slot',
            style: GoogleFonts.poppins(),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final plateNumber =
        _selectedVehicle?.licensePlate ?? _plateController.text.trim();
    if (plateNumber.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Please select a vehicle or enter a plate number',
            style: GoogleFonts.poppins(),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    // Check if start time is in the past
    if (!_isStartTimeNow &&
        _startDateTime
            .isBefore(DateTime.now().subtract(const Duration(minutes: 5)))) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Selected start time has already passed. Please select a future time.',
            style: GoogleFonts.poppins(),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    // If no payment method is chosen yet, open the payment picker modal
    if (_selectedPaymentMethod == null) {
      _showPaymentMethodPickerModal(context);
      return;
    }

    // If wallet is selected, verify balance upfront
    if (_selectedPaymentMethod == BookingPaymentMethod.wallet) {
      if (_walletBalance != null && _walletBalance! < _bookingFee.round()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Insufficient wallet balance (LKR $_walletBalance). Please top up or choose another payment method.',
              style: GoogleFonts.poppins(),
            ),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }
    }

    _createBooking(context);
  }

  void _showPaymentMethodPickerModal(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (modalContext) {
        final fee = _bookingFee;
        final hasSufficientWallet =
            _walletBalance != null && _walletBalance! >= fee.round();

        return Container(
          decoration: const BoxDecoration(
            color: AppColors.cardDark,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.textSecondary.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Choose Payment Method',
                style: GoogleFonts.poppins(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Total: ${widget.location.currency} ${fee.toStringAsFixed(2)} • ${_formatDate(_selectedDate)} at ${_formatTimeOfDay(_selectedTime)} (${_durationHours}h)',
                style: GoogleFonts.poppins(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 20),

              // Option 1: Pay using Wallet
              _buildModalPaymentOption(
                icon: Icons.account_balance_wallet_rounded,
                title: 'Pay using Digital Wallet',
                subtitle: _isLoadingWallet
                    ? 'Checking balance...'
                    : _walletBalance != null
                        ? 'Available balance: LKR $_walletBalance'
                        : 'Sentra Digital Wallet',
                badgeText: _isLoadingWallet
                    ? null
                    : hasSufficientWallet
                        ? 'Fastest'
                        : 'Low Balance',
                badgeColor:
                    hasSufficientWallet ? AppColors.success : AppColors.error,
                isSelected:
                    _selectedPaymentMethod == BookingPaymentMethod.wallet,
                onTap: () {
                  if (!hasSufficientWallet && !_isLoadingWallet) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          'Insufficient wallet balance (LKR ${_walletBalance ?? 0}). Please top up your wallet or choose another option.',
                          style: GoogleFonts.poppins(),
                        ),
                        backgroundColor: Colors.red,
                      ),
                    );
                    return;
                  }
                  Navigator.pop(modalContext);
                  setState(() {
                    _selectedPaymentMethod = BookingPaymentMethod.wallet;
                  });
                  _createBooking(context);
                },
              ),
              const SizedBox(height: 12),

              // Option 2: Pay using Card (Stripe)
              _buildModalPaymentOption(
                icon: Icons.credit_card_rounded,
                title: 'Pay using Card',
                subtitle: 'Instant & secure checkout via Stripe',
                badgeText: 'Stripe',
                badgeColor: AppColors.primary,
                isSelected: _selectedPaymentMethod == BookingPaymentMethod.card,
                onTap: () {
                  Navigator.pop(modalContext);
                  setState(() {
                    _selectedPaymentMethod = BookingPaymentMethod.card;
                  });
                  _createBooking(context);
                },
              ),
              const SizedBox(height: 12),

              // Option 3: Pay at Location using Money
              _buildModalPaymentOption(
                icon: Icons.payments_rounded,
                title: 'Pay at Location using Money',
                subtitle: 'Pay cash upon arrival at the parking facility',
                badgeText: 'Cash',
                badgeColor: AppColors.warning,
                isSelected: _selectedPaymentMethod == BookingPaymentMethod.cash,
                onTap: () {
                  Navigator.pop(modalContext);
                  setState(() {
                    _selectedPaymentMethod = BookingPaymentMethod.cash;
                  });
                  _createBooking(context);
                },
              ),
              const SizedBox(height: 16),
            ],
          ),
        );
      },
    );
  }

  Widget _buildModalPaymentOption({
    required IconData icon,
    required String title,
    required String subtitle,
    String? badgeText,
    Color? badgeColor,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isSelected
              ? AppColors.primary.withValues(alpha: 0.12)
              : AppColors.background,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isSelected ? AppColors.primary : AppColors.cardBorder,
            width: isSelected ? 1.8 : 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isSelected ? AppColors.primary : AppColors.cardDark,
                shape: BoxShape.circle,
              ),
              child: Icon(
                icon,
                color: isSelected ? Colors.white : AppColors.primary,
                size: 20,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          style: GoogleFonts.poppins(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textPrimary,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (badgeText != null) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: (badgeColor ?? AppColors.primary)
                                .withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badgeText,
                            style: GoogleFonts.poppins(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: badgeColor ?? AppColors.primary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: GoogleFonts.poppins(
                      fontSize: 11,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              isSelected
                  ? Icons.check_circle_rounded
                  : Icons.chevron_right_rounded,
              color: isSelected ? AppColors.primary : AppColors.textSecondary,
              size: 22,
            ),
          ],
        ),
      ),
    );
  }

  void _createBooking(BuildContext context) {
    FocusScope.of(context).unfocus();
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (userId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Please login to book a parking slot',
            style: GoogleFonts.poppins(),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final plateNumber =
        _selectedVehicle?.licensePlate ?? _plateController.text.trim();
    if (plateNumber.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Please select a vehicle or enter a plate number',
            style: GoogleFonts.poppins(),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final startTime = _startDateTime;
    final endTime = _endDateTime;
    final bookingFee = _bookingFee;

    context.read<BookingBloc>().add(
      CreateReservation(
        userId: userId,
        vehicleId: _selectedVehicle?.id,
        location: widget.location,
        spot: widget.spot,
        plateNumber: plateNumber,
        startTime: startTime,
        endTime: endTime,
        bookingFee: bookingFee,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocListener<BookingBloc, BookingState>(
      listener: (context, state) async {
        if (state.bookingSuccess && !_isPaying) {
          FocusScope.of(context).unfocus();
          await _handlePaymentFlow(context, state);
        } else if (state.errorMessage != null) {
          ErrorSanitizer.showError(context, state.errorMessage!);
          context.read<BookingBloc>().add(ClearBookingError());
        }
      },
      child: Container(
        decoration: const BoxDecoration(
          color: AppColors.cardDark,
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Handle bar
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.textSecondary.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 24),

                // Title
                Text(
                  'Book Parking Slot',
                  style: GoogleFonts.poppins(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),

                // Spot & Location info
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.primary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.primary,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.local_parking,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.spot.slotName,
                              style: GoogleFonts.poppins(
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            Text(
                              widget.location.name,
                              style: GoogleFonts.poppins(
                                fontSize: 14,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            widget.location.formattedPrice,
                            style: GoogleFonts.poppins(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: AppColors.primary,
                            ),
                          ),
                          Text(
                            'per hour',
                            style: GoogleFonts.poppins(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // Vehicle selection
                Text(
                  'Select Vehicle',
                  style: GoogleFonts.poppins(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),

                BlocBuilder<VehicleBloc, VehicleState>(
                  builder: (context, vehicleState) {
                    if (vehicleState.status == VehicleStatus.loading) {
                      return const Center(
                        child: CircularProgressIndicator(
                          color: AppColors.primary,
                        ),
                      );
                    }

                    final vehicles = vehicleState.vehicles;

                    if (vehicles.isEmpty && !_useManualPlate) {
                      return Column(
                        children: [
                          Text(
                            'No vehicles found. Enter plate number manually.',
                            style: GoogleFonts.poppins(
                              fontSize: 14,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 12),
                          _buildManualPlateInput(),
                        ],
                      );
                    }

                    return Column(
                      children: [
                        // Vehicle list
                        if (!_useManualPlate)
                          ...vehicles.map(
                            (vehicle) => _buildVehicleOption(vehicle),
                          ),

                        // Manual input toggle
                        if (!_useManualPlate && vehicles.isNotEmpty)
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _useManualPlate = true;
                                _selectedVehicle = null;
                              });
                            },
                            child: Text(
                              'Enter plate number manually',
                              style: GoogleFonts.poppins(
                                color: AppColors.primary,
                              ),
                            ),
                          ),

                        // Manual plate input
                        if (_useManualPlate) ...[
                          _buildManualPlateInput(),
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _useManualPlate = false;
                                _plateController.clear();
                              });
                            },
                            child: Text(
                              'Select from my vehicles',
                              style: GoogleFonts.poppins(
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
                const SizedBox(height: 24),

                // ── Date & Start Time Section ──
                Text(
                  'Date & Start Time',
                  style: GoogleFonts.poppins(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),

                Row(
                  children: [
                    // Date picker button
                    Expanded(
                      child: GestureDetector(
                        onTap: _pickDate,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.background,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.cardBorder,
                              width: 1,
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.calendar_month_rounded,
                                color: AppColors.primary,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Date',
                                      style: GoogleFonts.poppins(
                                        fontSize: 11,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                    Text(
                                      _formatDate(_selectedDate),
                                      style: GoogleFonts.poppins(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.textPrimary,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(
                                Icons.arrow_drop_down_rounded,
                                color: AppColors.textSecondary,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),

                    // Time picker button
                    Expanded(
                      child: GestureDetector(
                        onTap: _pickTime,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.background,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.cardBorder,
                              width: 1,
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.access_time_rounded,
                                color: AppColors.primary,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Time',
                                      style: GoogleFonts.poppins(
                                        fontSize: 11,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                    Text(
                                      _isStartTimeNow &&
                                              _isSameDay(
                                                  _selectedDate, DateTime.now())
                                          ? 'Now'
                                          : _formatTimeOfDay(_selectedTime),
                                      style: GoogleFonts.poppins(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.textPrimary,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(
                                Icons.arrow_drop_down_rounded,
                                color: AppColors.textSecondary,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                // Quick time chips (if today)
                if (_isSameDay(_selectedDate, DateTime.now())) ...[
                  Row(
                    children: [
                      _buildQuickTimeChip(
                        label: 'Now',
                        isSelected: _isStartTimeNow,
                        onTap: () {
                          setState(() {
                            _isStartTimeNow = true;
                            _selectedTime = TimeOfDay.now();
                          });
                        },
                      ),
                      const SizedBox(width: 8),
                      _buildQuickTimeChip(
                        label: '+30 mins',
                        isSelected: false,
                        onTap: () {
                          final target =
                              DateTime.now().add(const Duration(minutes: 30));
                          setState(() {
                            _isStartTimeNow = false;
                            _selectedTime = TimeOfDay(
                              hour: target.hour,
                              minute: target.minute,
                            );
                          });
                        },
                      ),
                      const SizedBox(width: 8),
                      _buildQuickTimeChip(
                        label: '+1 hour',
                        isSelected: false,
                        onTap: () {
                          final target =
                              DateTime.now().add(const Duration(hours: 1));
                          setState(() {
                            _isStartTimeNow = false;
                            _selectedTime = TimeOfDay(
                              hour: target.hour,
                              minute: target.minute,
                            );
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                ],

                // Schedule preview banner
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.cardBorder.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.info_outline_rounded,
                        color: AppColors.primary,
                        size: 16,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${_formatDate(_selectedDate)} at ${_formatTimeOfDay(_selectedTime)} → ${_formatTimeOfDay(TimeOfDay.fromDateTime(_endDateTime))} (${_durationHours}h)',
                          style: GoogleFonts.poppins(
                            fontSize: 12,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // Duration selection
                Text(
                  'Duration',
                  style: GoogleFonts.poppins(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),

                Row(
                  children: [
                    _buildDurationChip(1),
                    const SizedBox(width: 8),
                    _buildDurationChip(2),
                    const SizedBox(width: 8),
                    _buildDurationChip(4),
                    const SizedBox(width: 8),
                    _buildDurationChip(8),
                  ],
                ),
                const SizedBox(height: 24),

                // Payment Method selection section
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Payment Method',
                      style: GoogleFonts.poppins(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    GestureDetector(
                      onTap: () => _showPaymentMethodPickerModal(context),
                      child: Text(
                        'View Details',
                        style: GoogleFonts.poppins(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 3 Options Grid/Row
                Row(
                  children: [
                    _buildInlinePaymentChip(
                      method: BookingPaymentMethod.wallet,
                      icon: Icons.account_balance_wallet_rounded,
                      label: 'Wallet',
                      subtitle: _isLoadingWallet
                          ? '...'
                          : _walletBalance != null
                              ? 'LKR $_walletBalance'
                              : 'Prepaid',
                    ),
                    const SizedBox(width: 8),
                    _buildInlinePaymentChip(
                      method: BookingPaymentMethod.card,
                      icon: Icons.credit_card_rounded,
                      label: 'Card',
                      subtitle: 'Stripe',
                    ),
                    const SizedBox(width: 8),
                    _buildInlinePaymentChip(
                      method: BookingPaymentMethod.cash,
                      icon: Icons.payments_rounded,
                      label: 'Location',
                      subtitle: 'Cash',
                    ),
                  ],
                ),
                const SizedBox(height: 24),

                // Total cost
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.background,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Total',
                        style: GoogleFonts.poppins(
                          fontSize: 16,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      Text(
                        '${widget.location.currency} ${_bookingFee.toStringAsFixed(2)}',
                        style: GoogleFonts.poppins(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                          color: AppColors.primary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // Book button
                BlocBuilder<BookingBloc, BookingState>(
                  builder: (context, bookingState) {
                    final String buttonText;
                    if (_selectedPaymentMethod == BookingPaymentMethod.wallet) {
                      buttonText =
                          'Pay with Wallet • ${widget.location.currency} ${_bookingFee.toStringAsFixed(0)}';
                    } else if (_selectedPaymentMethod ==
                        BookingPaymentMethod.card) {
                      buttonText =
                          'Pay with Card • ${widget.location.currency} ${_bookingFee.toStringAsFixed(0)}';
                    } else if (_selectedPaymentMethod ==
                        BookingPaymentMethod.cash) {
                      buttonText =
                          'Confirm Booking (Pay at Location)';
                    } else {
                      buttonText = 'Confirm Booking';
                    }

                    return SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        onPressed: !bookingState.isLoading && !_isPaying
                            ? () => _onConfirmBookingPressed(context)
                            : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          disabledBackgroundColor: AppColors.textSecondary
                              .withValues(alpha: 0.3),
                        ),
                        child: bookingState.isLoading
                            ? _buildButtonLoading('Creating reservation...')
                            : _isPaying
                                ? _buildButtonLoading(
                                    _selectedPaymentMethod ==
                                            BookingPaymentMethod.wallet
                                        ? 'Processing wallet payment...'
                                        : _selectedPaymentMethod ==
                                                BookingPaymentMethod.cash
                                            ? 'Confirming booking...'
                                            : 'Opening Stripe payment...',
                                  )
                                : Text(
                                    buttonText,
                                    style: GoogleFonts.poppins(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 8),

                // Cancel button
                SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(
                      'Cancel',
                      style: GoogleFonts.poppins(
                        fontSize: 14,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQuickTimeChip({
    required String label,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected
              ? AppColors.primary.withValues(alpha: 0.2)
              : AppColors.background,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isSelected ? AppColors.primary : AppColors.cardBorder,
          ),
        ),
        child: Text(
          label,
          style: GoogleFonts.poppins(
            fontSize: 11,
            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
            color: isSelected ? AppColors.primary : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildInlinePaymentChip({
    required BookingPaymentMethod method,
    required IconData icon,
    required String label,
    required String subtitle,
  }) {
    final isSelected = _selectedPaymentMethod == method;

    return Expanded(
      child: GestureDetector(
        onTap: () {
          setState(() {
            _selectedPaymentMethod = method;
          });
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
          decoration: BoxDecoration(
            color: isSelected
                ? AppColors.primary.withValues(alpha: 0.15)
                : AppColors.background,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isSelected ? AppColors.primary : Colors.transparent,
              width: 1.8,
            ),
          ),
          child: Column(
            children: [
              Icon(
                icon,
                color: isSelected ? AppColors.primary : AppColors.textSecondary,
                size: 20,
              ),
              const SizedBox(height: 6),
              Text(
                label,
                style: GoogleFonts.poppins(
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                  color: isSelected ? AppColors.primary : AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: GoogleFonts.poppins(
                  fontSize: 10,
                  color: isSelected
                      ? AppColors.primary.withValues(alpha: 0.8)
                      : AppColors.textSecondary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVehicleOption(Vehicle vehicle) {
    final isSelected = _selectedVehicle?.id == vehicle.id;

    return GestureDetector(
      onTap: () {
        setState(() {
          _selectedVehicle = vehicle;
        });
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isSelected
              ? AppColors.primary.withValues(alpha: 0.15)
              : AppColors.background,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? AppColors.primary : Colors.transparent,
            width: 2,
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.directions_car,
              color: isSelected ? AppColors.primary : AppColors.textSecondary,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    vehicle.vehicleName ?? vehicle.licensePlate,
                    style: GoogleFonts.poppins(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  Text(
                    vehicle.licensePlate,
                    style: GoogleFonts.poppins(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (vehicle.isDefault)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  'Default',
                  style: GoogleFonts.poppins(
                    fontSize: 10,
                    color: AppColors.primary,
                  ),
                ),
              ),
            if (isSelected)
              const Icon(Icons.check_circle, color: AppColors.primary),
          ],
        ),
      ),
    );
  }

  Widget _buildManualPlateInput() {
    return TextField(
      controller: _plateController,
      textCapitalization: TextCapitalization.characters,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        hintText: 'Enter plate number (e.g., ABC-1234)',
        hintStyle: GoogleFonts.poppins(color: AppColors.textSecondary),
        filled: true,
        fillColor: AppColors.background,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        prefixIcon: const Icon(
          Icons.directions_car,
          color: AppColors.textSecondary,
        ),
      ),
      style: GoogleFonts.poppins(color: AppColors.textPrimary),
    );
  }

  Widget _buildDurationChip(int hours) {
    final isSelected = _durationHours == hours;

    return Expanded(
      child: GestureDetector(
        onTap: () {
          setState(() {
            _durationHours = hours;
          });
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: isSelected ? AppColors.primary : AppColors.background,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Center(
            child: Text(
              '${hours}h',
              style: GoogleFonts.poppins(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: isSelected ? Colors.white : AppColors.textSecondary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
