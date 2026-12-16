//+------------------------------------------------------------------+
//|                                                 EMA_VWAP_EA.mq5  |
//|  EMA + VWAP intraday trend strategy                              |
//|                                                                  |
//|  Rules (evaluated on each CLOSED bar):                           |
//|   - LONG  : EMA(11) > session VWAP and the bar closes above EMA  |
//|   - SHORT : EMA(11) < session VWAP and the bar closes below EMA  |
//|   - EXIT  : a bar closes back through the EMA                    |
//|             (long: close < EMA, short: close > EMA)              |
//|   - After one winning trade the EA stops trading for the day.    |
//|                                                                  |
//|  VWAP is anchored at the session start (default: midnight server |
//|  time) and uses typical price (H+L+C)/3 weighted by volume.      |
//+------------------------------------------------------------------+
#property copyright "EMA + VWAP strategy"
#property version   "1.00"
#property description "Buys when EMA > VWAP and a bar closes above the EMA; sells the mirror image."
#property description "Exits on a close back through the EMA. Stops for the day after one winner."

#include <Trade/Trade.mqh>

enum ENUM_VWAP_VOLUME
  {
   VWAP_VOL_REAL = 0,   // Real volume (falls back to tick volume if 0)
   VWAP_VOL_TICK = 1    // Tick volume
  };

//--- Strategy
input group "Strategy"
input int                InpEmaPeriod        = 11;            // EMA period
input ENUM_APPLIED_PRICE InpEmaPrice         = PRICE_CLOSE;   // EMA applied price
input bool               InpRequireCross     = false;         // Enter only on a fresh close through the EMA
input bool               InpStopAfterWinner  = true;          // Done for the day after one winning trade
input int                InpMaxTradesPerDay  = 0;             // Max entries per day (0 = unlimited)

//--- VWAP session
input group "VWAP session (server time)"
input int                InpSessionStartHour = 0;             // Session / VWAP reset hour
input int                InpSessionStartMin  = 0;             // Session / VWAP reset minute
input ENUM_VWAP_VOLUME   InpVwapVolume       = VWAP_VOL_REAL; // Volume used for VWAP

//--- Trading window
input group "Trading window (server time)"
input bool               InpUseWindow        = false;         // Restrict entries to a time window
input int                InpWindowStartHour  = 16;            // Window start hour
input int                InpWindowStartMin   = 30;            // Window start minute
input int                InpWindowEndHour    = 22;            // Window end hour
input int                InpWindowEndMin     = 55;            // Window end minute
input bool               InpFlatAtWindowEnd  = true;          // Close open position when the window ends

//--- Orders
input group "Orders"
input double             InpLots             = 1.0;           // Lot size
input int                InpStopLossPoints   = 0;             // Protective stop loss in points (0 = none)
input int                InpTakeProfitPoints = 0;             // Take profit in points (0 = none)
input ulong              InpMagic            = 20231111;      // Magic number
input int                InpSlippagePoints   = 10;            // Max slippage in points

//--- Globals
CTrade   g_trade;
int      g_emaHandle  = INVALID_HANDLE;
datetime g_lastBar    = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpEmaPeriod < 1)
     {
      Print("EMA period must be >= 1");
      return INIT_PARAMETERS_INCORRECT;
     }
   if(PeriodSeconds(_Period) >= PeriodSeconds(PERIOD_D1))
     {
      Print("This strategy needs an intraday timeframe (below D1).");
      return INIT_PARAMETERS_INCORRECT;
     }

   g_emaHandle = iMA(_Symbol, _Period, InpEmaPeriod, 0, MODE_EMA, InpEmaPrice);
   if(g_emaHandle == INVALID_HANDLE)
     {
      Print("Failed to create EMA handle, error ", GetLastError());
      return INIT_FAILED;
     }

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(InpSlippagePoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);

   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_emaHandle != INVALID_HANDLE)
      IndicatorRelease(g_emaHandle);
   Comment("");
  }

//+------------------------------------------------------------------+
//| Start of the session that contains time t                        |
//+------------------------------------------------------------------+
datetime SessionStart(const datetime t)
  {
   MqlDateTime dt;
   TimeToStruct(t, dt);
   dt.hour = InpSessionStartHour;
   dt.min  = InpSessionStartMin;
   dt.sec  = 0;
   datetime s = StructToTime(dt);
   if(s > t)
      s -= 86400;
   return s;
  }

//+------------------------------------------------------------------+
//| Session-anchored VWAP up to and including the bar at `shift`     |
//+------------------------------------------------------------------+
bool CalcVWAP(const int shift, double &vwap)
  {
   datetime barTime = iTime(_Symbol, _Period, shift);
   if(barTime == 0)
      return false;

   datetime sStart = SessionStart(barTime);
   MqlRates rates[];
   int n = CopyRates(_Symbol, _Period, sStart, barTime, rates);
   if(n <= 0)
      return false;

   double pv = 0.0, vol = 0.0;
   for(int i = 0; i < n; i++)
     {
      double v = (double)rates[i].tick_volume;
      if(InpVwapVolume == VWAP_VOL_REAL && rates[i].real_volume > 0)
         v = (double)rates[i].real_volume;
      double tp = (rates[i].high + rates[i].low + rates[i].close) / 3.0;
      pv  += tp * v;
      vol += v;
     }
   if(vol <= 0.0)
      return false;

   vwap = pv / vol;
   return true;
  }

//+------------------------------------------------------------------+
//| Minutes since midnight                                           |
//+------------------------------------------------------------------+
int MinuteOfDay(const datetime t)
  {
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return dt.hour * 60 + dt.min;
  }

//+------------------------------------------------------------------+
//| Is time t inside the trading window (handles windows past 00:00) |
//+------------------------------------------------------------------+
bool InWindow(const datetime t)
  {
   if(!InpUseWindow)
      return true;
   int now   = MinuteOfDay(t);
   int start = InpWindowStartHour * 60 + InpWindowStartMin;
   int end   = InpWindowEndHour * 60 + InpWindowEndMin;
   if(start <= end)
      return (now >= start && now < end);
   return (now >= start || now < end);
  }

//+------------------------------------------------------------------+
//| Find this EA's position on this symbol                           |
//+------------------------------------------------------------------+
bool GetPosition(long &type, ulong &ticket)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == InpMagic)
        {
         type   = PositionGetInteger(POSITION_TYPE);
         ticket = tk;
         return true;
        }
     }
   return false;
  }

//+------------------------------------------------------------------+
void CloseAllPositions()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == InpMagic)
        {
         if(!g_trade.PositionClose(tk))
            PrintFormat("Close failed for #%I64u: %u %s", tk,
                        g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
        }
     }
  }

//+------------------------------------------------------------------+
//| Entries taken and whether a winner was closed this session.      |
//| Net P/L per position = profit + swap + commission + fee.         |
//+------------------------------------------------------------------+
void SessionStats(const datetime sStart, int &entries, bool &hadWinner)
  {
   entries   = 0;
   hadWinner = false;

   if(!HistorySelect(sStart, TimeCurrent() + 60))
      return;

   ulong closedIds[];
   int   nClosed = 0;
   int   total   = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      if((ulong)HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;

      long entry = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entry == DEAL_ENTRY_IN)
         entries++;
      else if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_OUT_BY)
        {
         ulong pid = (ulong)HistoryDealGetInteger(tk, DEAL_POSITION_ID);
         bool known = false;
         for(int k = 0; k < nClosed; k++)
            if(closedIds[k] == pid) { known = true; break; }
         if(!known)
           {
            ArrayResize(closedIds, nClosed + 1);
            closedIds[nClosed++] = pid;
           }
        }
     }

   for(int k = 0; k < nClosed && !hadWinner; k++)
     {
      if(!HistorySelectByPosition(closedIds[k]))
         continue;
      double net = 0.0;
      int    nd  = HistoryDealsTotal();
      for(int i = 0; i < nd; i++)
        {
         ulong tk = HistoryDealGetTicket(i);
         if(tk == 0)
            continue;
         net += HistoryDealGetDouble(tk, DEAL_PROFIT)
              + HistoryDealGetDouble(tk, DEAL_SWAP)
              + HistoryDealGetDouble(tk, DEAL_COMMISSION)
              + HistoryDealGetDouble(tk, DEAL_FEE);
        }
      if(net > 0.0)
         hadWinner = true;
     }
  }

//+------------------------------------------------------------------+
double NormalizeLots(double lots)
  {
   double minL = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxL = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step > 0)
      lots = MathFloor(lots / step + 1e-9) * step;
   lots = MathMax(minL, MathMin(maxL, lots));
   return NormalizeDouble(lots, 8);
  }

//+------------------------------------------------------------------+
void OpenTrade(const bool isBuy)
  {
   double lots = NormalizeLots(InpLots);
   int    digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double price  = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_ASK)
                         : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sl = 0.0, tp = 0.0;
   if(InpStopLossPoints > 0)
      sl = NormalizeDouble(isBuy ? price - InpStopLossPoints * _Point
                                 : price + InpStopLossPoints * _Point, digits);
   if(InpTakeProfitPoints > 0)
      tp = NormalizeDouble(isBuy ? price + InpTakeProfitPoints * _Point
                                 : price - InpTakeProfitPoints * _Point, digits);

   bool ok = isBuy ? g_trade.Buy(lots, _Symbol, 0.0, sl, tp, "EMA+VWAP long")
                   : g_trade.Sell(lots, _Symbol, 0.0, sl, tp, "EMA+VWAP short");
   if(!ok)
      PrintFormat("%s failed: %u %s", isBuy ? "Buy" : "Sell",
                  g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   datetime now = TimeCurrent();

   //--- Flatten at the end of the trading window (checked every tick)
   long  posType;
   ulong posTicket;
   bool  hasPos = GetPosition(posType, posTicket);
   if(hasPos && InpUseWindow && InpFlatAtWindowEnd && !InWindow(now))
     {
      CloseAllPositions();
      hasPos = GetPosition(posType, posTicket);
     }

   //--- Everything else runs once per new bar, on the bar that just closed
   datetime barTime = iTime(_Symbol, _Period, 0);
   if(barTime == 0 || barTime == g_lastBar)
      return;

   double ema[];
   ArraySetAsSeries(ema, true);
   if(CopyBuffer(g_emaHandle, 0, 1, 2, ema) < 2)
      return;                       // indicator not ready, try again next tick

   double vwap;
   if(!CalcVWAP(1, vwap))
      return;

   double close1 = iClose(_Symbol, _Period, 1);
   double close2 = iClose(_Symbol, _Period, 2);
   if(close1 == 0.0 || close2 == 0.0)
      return;

   g_lastBar = barTime;             // bar successfully processed

   double ema1 = ema[0];            // EMA on the closed bar
   double ema2 = ema[1];            // EMA one bar earlier

   //--- Exit: close back through the EMA
   if(hasPos)
     {
      bool exitLong  = (posType == POSITION_TYPE_BUY  && close1 < ema1);
      bool exitShort = (posType == POSITION_TYPE_SELL && close1 > ema1);
      if(exitLong || exitShort)
        {
         CloseAllPositions();
         hasPos = GetPosition(posType, posTicket);
        }
     }

   //--- Daily state
   datetime sStart = SessionStart(now);
   int  entries;
   bool hadWinner;
   SessionStats(sStart, entries, hadWinner);

   bool doneForDay = (InpStopAfterWinner && hadWinner) ||
                     (InpMaxTradesPerDay > 0 && entries >= InpMaxTradesPerDay);

   Comment(StringFormat("EMA(%d): %s\nVWAP: %s\nEntries today: %d\nWinner today: %s\n%s",
                        InpEmaPeriod,
                        DoubleToString(ema1, _Digits),
                        DoubleToString(vwap, _Digits),
                        entries,
                        hadWinner ? "yes" : "no",
                        doneForDay ? "DONE FOR THE DAY" : "Active"));

   //--- Entry
   if(hasPos || doneForDay || !InWindow(now))
      return;

   // Don't trade on the very first bar of a new session (VWAP from one bar)
   if(SessionStart(iTime(_Symbol, _Period, 1)) != sStart)
      return;

   bool longSetup  = (ema1 > vwap) && (close1 > ema1);
   bool shortSetup = (ema1 < vwap) && (close1 < ema1);

   if(InpRequireCross)
     {
      longSetup  = longSetup  && (close2 <= ema2);
      shortSetup = shortSetup && (close2 >= ema2);
     }

   if(longSetup)
      OpenTrade(true);
   else if(shortSetup)
      OpenTrade(false);
  }
//+------------------------------------------------------------------+
