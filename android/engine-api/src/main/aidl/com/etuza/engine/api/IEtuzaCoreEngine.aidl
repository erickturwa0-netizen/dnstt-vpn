package com.etuza.engine.api;
interface IEtuzaCoreEngine {
 String getEngineId();
 boolean start(String configJson);
 void stop();
 boolean isRunning();
 int getLocalSocksPort();
 String getLastError();
}
