configuration Project4C {}
implementation {
   components MainC, Project4Node, ActiveMessageC, CommandHandlerC;
   components NeighborDiscoveryC, DistanceVectorC, TransportP;
   components new AMReceiverC(AM_PACK) as GeneralReceive;
   components new SimpleSendC(AM_PACK) as DataSender;
   components new TimerMilliC() as TransportRetryTimer;
   components new TimerMilliC() as TestConsumerTimer;

   Project4Node -> MainC.Boot;
   Project4Node.Receive -> GeneralReceive;
   Project4Node.AMPacket -> ActiveMessageC;
   Project4Node.AMControl -> ActiveMessageC;
   Project4Node.Sender -> DataSender;
   Project4Node.CommandHandler -> CommandHandlerC;
   Project4Node.NeighborDiscovery -> NeighborDiscoveryC;
   Project4Node.DistanceVector -> DistanceVectorC;
   DistanceVectorC.Neighbors -> NeighborDiscoveryC;

   Project4Node.Transport -> TransportP;
   TransportP.Network -> Project4Node.TransportNetwork;
   TransportP.Boot -> MainC.Boot;
   TransportP.RetryTimer -> TransportRetryTimer;
   Project4Node.ConsumerTimer -> TestConsumerTimer;
}
