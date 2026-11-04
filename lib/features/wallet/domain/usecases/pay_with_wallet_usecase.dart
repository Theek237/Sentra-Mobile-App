import 'package:dartz/dartz.dart';
import '../../../../core/errors/failure.dart';
import '../../../../core/usecases/usecase.dart';
import '../entities/wallet.dart';
import '../repositories/wallet_repository.dart';

class PayWithWalletParams {
  final double amount;
  final String description;
  final String? reservationId;

  const PayWithWalletParams({
    required this.amount,
    required this.description,
    this.reservationId,
  });
}

class PayWithWalletUseCase implements UseCase<Wallet, PayWithWalletParams> {
  final WalletRepository repository;

  PayWithWalletUseCase(this.repository);

  @override
  Future<Either<Failure, Wallet>> call(PayWithWalletParams params) {
    return repository.payWithWallet(
      amount: params.amount,
      description: params.description,
      reservationId: params.reservationId,
    );
  }
}

