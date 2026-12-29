import WalletNetworking

func forbidden(rpc: EthereumRPC) {
    _ = EthereumBroadcastClient(rpc: rpc)
}
