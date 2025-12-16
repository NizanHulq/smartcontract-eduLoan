// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title EduLoan - simple education loan manager for Mantle Network
/// @notice Borrowers request tuition loans, an admin approves or rejects them, and installments are tracked on-chain.
contract EduLoan {
    enum LoanStatus {
        Pending,
        Active,
        Rejected,
        Completed,
        Defaulted
    }

    struct Loan {
        address borrower;
        uint256 principal;
        uint256 interestBps;
        uint256 totalDebt;
        uint256 installmentAmount; // base installment amount before distributing remainder
        uint8 installmentCount;
        uint8 paidInstallments;
        uint64 installmentInterval;
        uint64 startDate;
        LoanStatus status;
    }

    struct Installment {
        uint256 dueDate;
        uint256 amount;
        bool paid;
    }

    address public immutable admin;
    uint256 public nextLoanId = 1;
    uint64 public constant MIN_INTERVAL = 1 days;
    uint64 public constant GRACE_PERIOD = 7 days;

    mapping(uint256 => Loan) public loans;
    mapping(uint256 => Installment[]) public loanInstallments;
    mapping(address => uint256[]) public borrowerLoans;

    event LoanRequested(
        uint256 indexed loanId,
        address indexed borrower,
        uint256 principal,
        uint256 interestBps,
        uint8 installmentCount,
        uint64 installmentInterval
    );
    event LoanApproved(uint256 indexed loanId, address indexed borrower, uint256 principal);
    event LoanRejected(uint256 indexed loanId, address indexed borrower);
    event InstallmentPaid(
        uint256 indexed loanId,
        uint8 installmentIndex,
        uint256 amount,
        uint256 dueDate,
        uint256 paidAt
    );
    event MarkedDefault(uint256 indexed loanId, uint256 missedDueDate, uint256 markedAt);
    event PoolFunded(address indexed from, uint256 amount);
    event PoolWithdrawn(address indexed to, uint256 amount);

    modifier onlyAdmin() {
        require(msg.sender == admin, "Not admin");
        _;
    }

    modifier existingLoan(uint256 loanId) {
        require(loans[loanId].borrower != address(0), "Loan not found");
        _;
    }

    modifier onlyBorrower(uint256 loanId) {
        require(loans[loanId].borrower == msg.sender, "Not borrower");
        _;
    }

    constructor() {
        admin = msg.sender;
    }

    /// @notice Deposit liquidity so the contract can disburse approved loans.
    function fundPool() external payable {
        require(msg.value > 0, "No value sent");
        emit PoolFunded(msg.sender, msg.value);
    }

    /// @notice Request an education loan.
    /// @param principal Amount requested (wei).
    /// @param interestBps Interest in basis points (100 bps = 1%).
    /// @param installmentCount Number of installments to repay with.
    /// @param installmentInterval Time between installments in seconds.
    function requestLoan(
        uint256 principal,
        uint256 interestBps,
        uint8 installmentCount,
        uint64 installmentInterval
    ) external returns (uint256 loanId) {
        require(principal > 0, "Principal required");
        require(installmentCount > 0, "Installment count required");
        require(installmentInterval >= MIN_INTERVAL, "Interval too short");
        require(interestBps <= 5_000, "Interest too high"); // cap at 50% to avoid absurd requests

        loanId = nextLoanId++;
        uint256 interest = (principal * interestBps) / 10_000;
        uint256 totalDebt = principal + interest;
        uint256 baseInstallment = totalDebt / installmentCount;

        loans[loanId] = Loan({
            borrower: msg.sender,
            principal: principal,
            interestBps: interestBps,
            totalDebt: totalDebt,
            installmentAmount: baseInstallment,
            installmentCount: installmentCount,
            paidInstallments: 0,
            installmentInterval: installmentInterval,
            startDate: 0,
            status: LoanStatus.Pending
        });

        borrowerLoans[msg.sender].push(loanId);
        emit LoanRequested(loanId, msg.sender, principal, interestBps, installmentCount, installmentInterval);
    }

    /// @notice Approve and disburse a pending loan.
    function approveLoan(uint256 loanId) external onlyAdmin existingLoan(loanId) {
        Loan storage loan = loans[loanId];
        require(loan.status == LoanStatus.Pending, "Loan not pending");
        require(address(this).balance >= loan.principal, "Insufficient pool");

        loan.status = LoanStatus.Active;
        loan.startDate = uint64(block.timestamp);
        _buildSchedule(loanId, loan);

        (bool sent, ) = payable(loan.borrower).call{value: loan.principal}("");
        require(sent, "Disbursement failed");
        emit LoanApproved(loanId, loan.borrower, loan.principal);
    }

    /// @notice Reject a pending loan request.
    function rejectLoan(uint256 loanId) external onlyAdmin existingLoan(loanId) {
        Loan storage loan = loans[loanId];
        require(loan.status == LoanStatus.Pending, "Loan not pending");
        loan.status = LoanStatus.Rejected;
        emit LoanRejected(loanId, loan.borrower);
    }

    /// @notice Pay the next due installment. Exact amount is required to keep accounting simple.
    function payInstallment(uint256 loanId) external payable existingLoan(loanId) onlyBorrower(loanId) {
        Loan storage loan = loans[loanId];
        require(loan.status == LoanStatus.Active, "Loan not active");
        _markDefaultIfOverdue(loanId, loan);
        require(loan.status == LoanStatus.Active, "Loan defaulted");
        require(loan.paidInstallments < loan.installmentCount, "Loan already paid");

        Installment storage installment = loanInstallments[loanId][loan.paidInstallments];
        require(msg.value == installment.amount, "Incorrect amount");
        require(block.timestamp <= installment.dueDate + GRACE_PERIOD, "Payment too late");

        installment.paid = true;
        loan.paidInstallments += 1;

        if (loan.paidInstallments == loan.installmentCount) {
            loan.status = LoanStatus.Completed;
        }

        emit InstallmentPaid(
            loanId,
            loan.paidInstallments,
            installment.amount,
            installment.dueDate,
            block.timestamp
        );
    }

    /// @notice Mark a loan as defaulted if the current installment is overdue.
    function markDefault(uint256 loanId) external existingLoan(loanId) {
        Loan storage loan = loans[loanId];
        _markDefaultIfOverdue(loanId, loan);
    }

    /// @notice Withdraw repayments or unused liquidity from the pool.
    function withdraw(uint256 amount, address payable to) external onlyAdmin {
        require(amount > 0, "Amount required");
        require(amount <= address(this).balance, "Insufficient balance");
        (bool sent, ) = to.call{value: amount}("");
        require(sent, "Withdraw failed");
        emit PoolWithdrawn(to, amount);
    }

    /// @notice View helper to get the next installment data.
    function nextInstallment(uint256 loanId)
        external
        view
        existingLoan(loanId)
        returns (uint256 dueDate, uint256 amount, bool paid)
    {
        Loan storage loan = loans[loanId];
        if (loan.paidInstallments >= loan.installmentCount) {
            return (0, 0, true);
        }
        Installment storage installment = loanInstallments[loanId][loan.paidInstallments];
        return (installment.dueDate, installment.amount, installment.paid);
    }

    function _buildSchedule(uint256 loanId, Loan storage loan) internal {
        delete loanInstallments[loanId];
        uint256 baseInstallment = loan.installmentAmount;
        uint256 remainder = loan.totalDebt - (baseInstallment * loan.installmentCount);
        uint256 dueDate = loan.startDate + loan.installmentInterval;

        for (uint8 i = 0; i < loan.installmentCount; i++) {
            uint256 amount = baseInstallment;
            if (i == loan.installmentCount - 1) {
                amount += remainder;
            }
            loanInstallments[loanId].push(Installment({dueDate: dueDate, amount: amount, paid: false}));
            dueDate += loan.installmentInterval;
        }
    }

    function _markDefaultIfOverdue(uint256 loanId, Loan storage loan) internal {
        if (loan.status != LoanStatus.Active) {
            return;
        }
        if (loan.paidInstallments >= loan.installmentCount) {
            return;
        }
        Installment storage installment = loanInstallments[loanId][loan.paidInstallments];
        if (block.timestamp > installment.dueDate + GRACE_PERIOD) {
            loan.status = LoanStatus.Defaulted;
            emit MarkedDefault(loanId, installment.dueDate, block.timestamp);
        }
    }
}
