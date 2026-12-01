//+------------------------------------------------------------------+
//|                              NY-Opening-Gaps-Midnight-Open.mq5   |
//|                                                    Kiama Trading |
//+------------------------------------------------------------------+
// Draws, using New York time (US DST handled automatically):
//   - NWOG : New Week Opening Gap  (Friday 17:00 NY close -> Sunday 18:00 NY open)
//   - NDOG : New Day Opening Gap   (17:00 NY close -> 18:00 NY open, Mon-Thu)
//   - C.E. : Consequent Encroachment (50% midpoint) of every gap
//   - Midnight Open : purple line at the 00:00 NY open price, from midnight to the 17:00 NY close
//
// Prices are taken from M1 data so the levels are exact on any chart timeframe.
//+------------------------------------------------------------------+
#property copyright   "Kiama Trading"
#property version     "1.00"
#property description "NWOG / NDOG with C.E. and the New York midnight open, all in New York time."
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

// ==========================================
// SERVER CLOCK MODES (same logic as the EAs)
// ==========================================
enum ENUM_SERVER_CLOCK {
   CLOCK_NY_PLUS_7 = 0, // Server = New York + 7h all year (most gold / FX brokers)
   CLOCK_EU_DST    = 1, // Server = EET/EEST (follows EU DST: UTC+3 summer / UTC+2 winter)
   CLOCK_FIXED     = 2, // Fixed UTC offset (uses ServerUTCOffsetHours)
   CLOCK_AUTO_LIVE = 3  // Detect from PC clock (current offset applied to all history)
};

// ==========================================
// INPUTS
// ==========================================
input group "Time zone"
input ENUM_SERVER_CLOCK ServerClock          = CLOCK_NY_PLUS_7;
input double            ServerUTCOffsetHours = 2.0; // Used when ServerClock = Fixed
input double            UserUTCOffsetHours   = 3.0; // Used when ServerClock = Auto (your PC's current UTC offset)

input group "Session (New York time)"
input int  DailyCloseHourNY = 17; // Gap close price = last M1 bar before this NY hour
input int  DailyOpenHourNY  = 18; // Gap open price  = first M1 bar at/after this NY hour

input group "History"
input int  LookbackDays     = 40; // Days of M1 data to scan (needs ~7 per NWOG)
input int  MaxNWOG          = 5;  // How many recent NWOGs to show
input int  MaxNDOG          = 5;  // How many recent NDOGs to show
input int  MaxMidnightLines = 5;  // How many recent midnight opens to show
input int  ExtendBarsRight  = 15; // How far gaps extend past the current bar

input group "NWOG"
input bool            ShowNWOG      = true;
input color           NWOGColor     = C'70,130,180';
input color           NWOGCEColor   = clrDodgerBlue;
input ENUM_LINE_STYLE NWOGCEStyle   = STYLE_DASH;

input group "NDOG"
input bool            ShowNDOG      = true;
input color           NDOGColor     = C'184,134,11';
input color           NDOGCEColor   = clrGold;
input ENUM_LINE_STYLE NDOGCEStyle   = STYLE_DOT;

input group "Midnight Open"
input bool            ShowMidnightOpen = true;
input color           MidnightColor    = clrPurple;
input int             MidnightWidth    = 2;
input ENUM_LINE_STYLE MidnightStyle    = STYLE_SOLID;

input group "Display"
input bool ShowLabels    = true;
input bool FillGaps      = true;
input int  LabelFontSize = 8;

// ==========================================
// GLOBALS
// ==========================================
#define PREFIX "NYGAPS_"

struct Gap {
   bool     weekly;
   datetime closeTime; // server time of the last bar before the close
   double   closePx;
   datetime openTime;  // server time of the first bar of the new session
   double   openPx;
};

int      autoServerOffsetSec = 0;
datetime lastChartBar        = 0;

// ==========================================
// TIME HANDLING (UTC -> NEW YORK WITH US DST)
// ==========================================

// Last Sunday of the given month (March or October) at the given UTC hour.
datetime LastSundayUTC(int year, int month, int hour) {
   MqlDateTime d;
   ZeroMemory(d);
   d.year = year; d.mon = month; d.day = 31;
   TimeToStruct(StructToTime(d), d);
   MqlDateTime s;
   ZeroMemory(s);
   s.year = year; s.mon = month; s.day = 31 - d.day_of_week; s.hour = hour;
   return StructToTime(s);
}

// New York's offset from UTC in seconds for a given UTC time.
// US DST: 2nd Sunday of March 07:00 UTC -> 1st Sunday of November 06:00 UTC.
int GetNYOffsetSeconds(datetime utc) {
   MqlDateTime u;
   TimeToStruct(utc, u);

   MqlDateTime d;
   ZeroMemory(d);
   d.year = u.year; d.mon = 3; d.day = 1;
   TimeToStruct(StructToTime(d), d);
   MqlDateTime s;
   ZeroMemory(s);
   s.year = u.year; s.mon = 3; s.day = 1 + ((7 - d.day_of_week) % 7) + 7; s.hour = 7;
   datetime dstStart = StructToTime(s);

   ZeroMemory(d);
   d.year = u.year; d.mon = 11; d.day = 1;
   TimeToStruct(StructToTime(d), d);
   MqlDateTime e;
   ZeroMemory(e);
   e.year = u.year; e.mon = 11; e.day = 1 + ((7 - d.day_of_week) % 7); e.hour = 6;
   datetime dstEnd = StructToTime(e);

   return (utc >= dstStart && utc < dstEnd) ? -4 * 3600 : -5 * 3600;
}

void UpdateAutoOffset() {
   datetime utcNow = TimeLocal() - (int)MathRound(UserUTCOffsetHours * 3600.0);
   long diff = (long)(TimeTradeServer() - utcNow);
   autoServerOffsetSec = (int)(MathRound((double)diff / 900.0) * 900.0);
}

// Converts a broker server timestamp into New York wall-clock time.
datetime ServerToNY(datetime serverT) {
   ENUM_SERVER_CLOCK mode = ServerClock;
   if(mode == CLOCK_AUTO_LIVE && MQLInfoInteger(MQL_TESTER)) mode = CLOCK_NY_PLUS_7;

   if(mode == CLOCK_NY_PLUS_7) return serverT - 7 * 3600;

   int serverOff;
   if(mode == CLOCK_EU_DST) {
      datetime utcGuess = serverT - 3 * 3600;
      MqlDateTime u;
      TimeToStruct(utcGuess, u);
      datetime euStart = LastSundayUTC(u.year, 3, 1);
      datetime euEnd   = LastSundayUTC(u.year, 10, 1);
      serverOff = (utcGuess >= euStart && utcGuess < euEnd) ? 3 * 3600 : 2 * 3600;
   } else if(mode == CLOCK_FIXED) {
      serverOff = (int)MathRound(ServerUTCOffsetHours * 3600.0);
   } else {
      serverOff = autoServerOffsetSec;
   }

   datetime utc = serverT - serverOff;
   return utc + GetNYOffsetSeconds(utc);
}

// ==========================================
// DRAWING HELPERS
// ==========================================
void SetCommon(string name, color clr, string tip) {
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}

void DrawHLine(string name, datetime t1, datetime t2, double price, color clr,
               ENUM_LINE_STYLE style, int width, string tip) {
   if(!ObjectCreate(0, name, OBJ_TREND, 0, t1, price, t2, price)) return;
   SetCommon(name, clr, tip);
   ObjectSetInteger(0, name, OBJPROP_STYLE, style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, name, OBJPROP_RAY_RIGHT, false);
   ObjectSetInteger(0, name, OBJPROP_RAY_LEFT, false);
   ObjectSetInteger(0, name, OBJPROP_BACK, false);
}

void DrawText(string name, datetime t, double price, string text, color clr, ENUM_ANCHOR_POINT anchor) {
   if(!ShowLabels) return;
   if(!ObjectCreate(0, name, OBJ_TEXT, 0, t, price)) return;
   SetCommon(name, clr, text);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, LabelFontSize);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, anchor);
}

void DrawGap(const Gap &g, datetime rightEdge) {
   string kind = g.weekly ? "NWOG" : "NDOG";
   string base = PREFIX + kind + "_" + IntegerToString((long)g.openTime);
   color  boxClr = g.weekly ? NWOGColor : NDOGColor;
   color  ceClr  = g.weekly ? NWOGCEColor : NDOGCEColor;
   ENUM_LINE_STYLE ceStyle = g.weekly ? NWOGCEStyle : NDOGCEStyle;

   double top = MathMax(g.closePx, g.openPx);
   double bot = MathMin(g.closePx, g.openPx);
   double ce  = (top + bot) / 2.0;
   string day = TimeToString(ServerToNY(g.openTime), TIME_DATE);
   string tip = StringFormat("%s %s  High %s  Low %s  C.E. %s", kind, day,
                             DoubleToString(top, _Digits), DoubleToString(bot, _Digits),
                             DoubleToString(ce, _Digits));

   string box = base + "_box";
   if(ObjectCreate(0, box, OBJ_RECTANGLE, 0, g.openTime, top, rightEdge, bot)) {
      SetCommon(box, boxClr, tip);
      ObjectSetInteger(0, box, OBJPROP_FILL, FillGaps);
      ObjectSetInteger(0, box, OBJPROP_BACK, true);
      ObjectSetInteger(0, box, OBJPROP_WIDTH, 1);
   }

   DrawHLine(base + "_ce", g.openTime, rightEdge, ce, ceClr, ceStyle, 1, tip);
   DrawText(base + "_lbl", rightEdge, top, kind + " " + day, boxClr, ANCHOR_RIGHT_LOWER);
   DrawText(base + "_celbl", rightEdge, ce, "C.E. " + DoubleToString(ce, _Digits), ceClr, ANCHOR_LEFT);
}

// ==========================================
// CORE: SCAN M1 DATA AND DRAW
// ==========================================
bool Rebuild() {
   if(ServerClock == CLOCK_AUTO_LIVE) UpdateAutoOffset();

   datetime now  = TimeCurrent();
   datetime from = now - (datetime)(LookbackDays * 86400);
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, PERIOD_M1, from, now, r);
   if(n <= 0) return false; // history still loading, retry later

   Gap      gaps[];
   int      gapCount = 0;
   datetime midTime[];
   datetime midEnd[];
   double   midPx[];
   int      midCount = 0;

   bool     haveClose     = false;
   double   lastClosePx   = 0.0;
   datetime lastCloseTime = 0;
   long     prevSession   = -1;
   long     lastMidDay    = -1;

   for(int i = 0; i < n; i++) {
      datetime ny = ServerToNY(r[i].time);
      MqlDateTime d;
      TimeToStruct(ny, d);

      // Trading session id: a new session starts at DailyOpenHourNY (e.g. 18:00 NY)
      long session = ((long)ny + (24 - DailyOpenHourNY) * 3600) / 86400;

      if(prevSession != -1 && session != prevSession && haveClose) {
         Gap g;
         g.closeTime = lastCloseTime;
         g.closePx   = lastClosePx;
         g.openTime  = r[i].time;
         g.openPx    = r[i].open;
         g.weekly    = (r[i].time - lastCloseTime) > 24 * 3600;
         ArrayResize(gaps, gapCount + 1, 64);
         gaps[gapCount++] = g;
      }
      prevSession = session;

      // Track the close: skip bars printed between the close and the reopen hour
      if(d.hour < DailyCloseHourNY || d.hour >= DailyOpenHourNY) {
         lastClosePx   = r[i].close;
         lastCloseTime = r[i].time;
         haveClose     = true;
      }

      // Midnight open: first bar of each NY weekday at 00:xx
      long nyDay = (long)ny / 86400;
      if(d.hour == 0 && nyDay != lastMidDay && d.day_of_week >= 1 && d.day_of_week <= 5) {
         lastMidDay = nyDay;
         int secOfDay = d.min * 60 + d.sec;
         ArrayResize(midTime, midCount + 1, 32);
         ArrayResize(midEnd,  midCount + 1, 32);
         ArrayResize(midPx,   midCount + 1, 32);
         midTime[midCount] = r[i].time;
         midEnd[midCount]  = r[i].time - secOfDay + DailyCloseHourNY * 3600;
         midPx[midCount]   = r[i].open;
         midCount++;
      }
   }

   ObjectsDeleteAll(0, PREFIX);

   datetime rightEdge = now + (datetime)(ExtendBarsRight * PeriodSeconds(_Period));

   // Newest first, keep only the most recent N of each kind
   int shownW = 0, shownD = 0;
   for(int i = gapCount - 1; i >= 0; i--) {
      if(gaps[i].weekly) {
         if(!ShowNWOG || shownW >= MaxNWOG) continue;
         shownW++;
      } else {
         if(!ShowNDOG || shownD >= MaxNDOG) continue;
         shownD++;
      }
      DrawGap(gaps[i], rightEdge);
   }

   if(ShowMidnightOpen) {
      int shownM = 0;
      for(int i = midCount - 1; i >= 0 && shownM < MaxMidnightLines; i--, shownM++) {
         string name = PREFIX + "MID_" + IntegerToString((long)midTime[i]);
         string txt  = "Midnight Open " + DoubleToString(midPx[i], _Digits);
         DrawHLine(name, midTime[i], midEnd[i], midPx[i], MidnightColor, MidnightStyle, MidnightWidth,
                   txt + "  " + TimeToString(ServerToNY(midTime[i]), TIME_DATE));
         DrawText(name + "_lbl", midTime[i], midPx[i], txt, MidnightColor, ANCHOR_LEFT_LOWER);
      }
   }

   ChartRedraw(0);
   return true;
}

// ==========================================
// EVENT HANDLERS
// ==========================================
int OnInit() {
   if(DailyCloseHourNY < 0 || DailyCloseHourNY > 23 || DailyOpenHourNY < DailyCloseHourNY || DailyOpenHourNY > 24) {
      Print("[NYGAPS] Invalid session hours. Need 0 <= DailyCloseHourNY <= DailyOpenHourNY <= 24.");
      return INIT_PARAMETERS_INCORRECT;
   }
   IndicatorSetString(INDICATOR_SHORTNAME, "NY Gaps + Midnight Open");
   EventSetTimer(30); // keeps the right edge moving and picks up late-loading M1 history
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason) {
   EventKillTimer();
   ObjectsDeleteAll(0, PREFIX);
   ChartRedraw(0);
}

void OnTimer() {
   Rebuild();
}

int OnCalculate(const int rates_total, const int prev_calculated, const datetime &time[],
                const double &open[], const double &high[], const double &low[], const double &close[],
                const long &tick_volume[], const long &volume[], const int &spread[]) {
   if(rates_total <= 0) return 0;
   datetime newest = time[rates_total - 1];
   if(prev_calculated == 0 || newest != lastChartBar) {
      if(!Rebuild()) return 0; // M1 history not ready yet: try again on the next tick
      lastChartBar = newest;
   }
   return rates_total;
}
//+------------------------------------------------------------------+
