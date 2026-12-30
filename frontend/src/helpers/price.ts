// About 45,000 gas for each ticket. The last ones also pay for the swap and the VRF request.
export function estimateGas(ticketCount: number, isFinalStep: boolean) {
  return BigInt(150000 + ticketCount * 50000 + (isFinalStep ? 1000000 : 0));
}
