with Ada.Numerics;
with Ada.Numerics.Elementary_Functions;
with Beep.Audio.Shared;
with Beep.Core.Types;

package body Beep.Audio.Mixer is
   use Beep.Core.Types;

   Two_Pi : constant Float := 2.0 * Ada.Numerics.Pi;

   --  Per-sample decay factor derived from the per-call decay parameter.
   --  The existing per-call rate (0.992 per ~50 ms snapshot) is normalized
   --  to a per-sample rate at 44.1 kHz: 0.992^(44100/50) per sample.
   --  We compute it as exp(ln(Decay) * (Sample_Rate / Snapshot_Us * 1e6)).
   --  For simplicity and determinism, use a fixed reference:
   --  Snapshot interval was 50 ms = 0.05 s; at 44100 Hz that is 2205 samples.
   --  Per-sample factor = Decay ** (1/2205).
   function Per_Sample_Decay (Decay_Per_Call : Float) return Float is
      use Ada.Numerics.Elementary_Functions;
   begin
      if Decay_Per_Call <= 0.0 then
         return 0.0;
      end if;
      --  2205 samples per 50 ms snapshot at 44.1 kHz
      return Float (Exp (Log (Decay_Per_Call) / 2205.0));
   end Per_Sample_Decay;

   --  Amplitude envelope for one sample of a voice.
   --
   --  Foreground accents: a short linear triangle (fast attack, quick release)
   --  so ticks and chirps stay punchy and clearly discrete.
   --
   --  Background layers (drones, sustained sweeps): smooth raised-cosine
   --  ramps on fixed *time* windows (90 ms attack, 220 ms release) so they
   --  fade in and out gently and sit underneath the foreground without any
   --  audible click or edge, regardless of how long the voice lasts.
   function Envelope (Frame : Natural; Total : Positive; Background : Boolean) return Float is
      N : constant Float := Float (Frame) / Float (Total);
      --  Time-based smooth ramp for background voices.
      procedure Background_Env (T_Ms, Total_Ms : Float; Result : out Float) is
         Attack   : constant Float := 90.0;
         Release  : constant Float := 220.0;
         Pi       : constant Float := 3.14159265358979;
      begin
         if T_Ms <= 0.0 or else T_Ms >= Total_Ms then
            Result := 0.0;
         elsif T_Ms < Attack then
            --  Raised cosine 0 -> 1.
            Result := 0.5 - 0.5 * Ada.Numerics.Elementary_Functions.Cos (Pi * T_Ms / Attack);
         elsif T_Ms > Total_Ms - Release then
            --  Raised cosine 1 -> 0.
            Result := 0.5 - 0.5 * Ada.Numerics.Elementary_Functions.Cos (Pi * (Total_Ms - T_Ms) / Release);
         else
            Result := 1.0;
         end if;
      end Background_Env;
   begin
      if Frame >= Total then
         return 0.0;
      end if;

      if Background then
         declare
            Env_Out : Float;
         begin
            Background_Env (Float (Frame) / 44.1, Float (Total) / 44.1, Env_Out);
            return Env_Out;
         end;
      end if;

      --  Foreground: punchy linear triangle.
      if N < 0.08 then
         return N / 0.08;
      elsif N > 0.88 then
         return (1.0 - N) / 0.12;
      else
         return 1.0;
      end if;
   end Envelope;

   procedure Reset (M : in out Mixer_State) is
   begin
      M.Voices := (others => (others => <>));
      M.Ambient := (others => <>);
      M.Sequence := 0;
   end Reset;

   procedure Add_Event
     (M      : in out Mixer_State;
      Event  : Sound_Event;
      Params : Mix_Parameters)
   is
      use type Positive;
      Duration_Ms : constant Positive := Shared.Effective_Duration_Ms (Event);
      --  44100 Hz reference for frame count
      Frames      : constant Positive := Positive (44_100 * Duration_Ms / 1000);
      Frequency   : constant Float := Shared.Motif_Frequency (Event.Motif);
      --  Reinforcing partial for the "mid" layer.
      --
      --  For most motifs a sub-octave partial (0.62x) adds warmth. But for the
      --  low motifs (Drone 90 / Hum 120 / Wobble 150 Hz) that sub-octave
      --  partial lands in the 55-95 Hz range, below the practical low-pass
      --  edge (~120 Hz) of laptop / phone / monitor speakers, so it plays weak
      --  or muddy instead of clean. For those, reinforce one octave ABOVE the
      --  fundamental (2x) so the energy sits in the passband where the speaker
      --  actually moves air.
      --
      --  Rule: use the sub-octave partial unless it would fall below 120 Hz,
      --  in which case use the octave above.
      Mid_Freq    : constant Float :=
        (if Frequency * 0.62 < 120.0 then Frequency * 2.0
         else Frequency * 0.62);
      Mid_Blend   : constant Float :=
        Shared.Mid_Blend_For_Motif (Event.Motif, Event.Timestamp,
                                   Params.Mid_Min, Params.Mid_Max);
      Fore_Attn   : constant Float := 1.0 - Mid_Blend * Params.Fore_Attn;
      --  Background layers (drones, sustained sweeps) sit quietly under the
      --  foreground accents.  A flat 0.45 keeps them audible but well below
      --  a tick or chirp; the soft limiter then leaves them untouched.
      Raw_Gain    : constant Float := Shared.Clamp01 (Event.Gain);
      Gain        : constant Float :=
        (if Shared.Is_Background_Motif (Event.Motif) then Raw_Gain * 0.45
         else Raw_Gain);
      Slot        : Natural;
      Min_Seq     : Natural := Natural'Last;
   begin
      --  Find a free slot or the oldest active voice (lowest sequence).
      Slot := 0;
      for I in Voice_Array'Range loop
         if not M.Voices (I).Active then
            Slot := I;
            exit;
         end if;
         if M.Voices (I).Sequence < Min_Seq then
            Min_Seq := M.Voices (I).Sequence;
            Slot := I;
         end if;
      end loop;

      M.Sequence := M.Sequence + 1;

      M.Voices (Slot).Active := True;
      M.Voices (Slot).Sequence := M.Sequence;
      M.Voices (Slot).Frequency := Frequency;
      M.Voices (Slot).Mid_Frequency := Mid_Freq;
      M.Voices (Slot).Gain := Gain;
      M.Voices (Slot).Total_Frames := Frames;
      M.Voices (Slot).Frame := 0;
      M.Voices (Slot).Fore_Phase := 0.0;
      M.Voices (Slot).Mid_Phase := 0.0;
      M.Voices (Slot).Mid_Blend := Mid_Blend;
      M.Voices (Slot).Fore_Attn := Fore_Attn;
      M.Voices (Slot).Is_Background := Shared.Is_Background_Motif (Event.Motif);

      --  Ambient drive for ambient motifs.
      --  drive = base drive + gain * foreground-attenuation weight, shaped
      --  per motif, level = drive * Ambient_Max, capped at Ambient_Max.
      if Shared.Is_Ambient_Motif (Event.Motif) then
         declare
            Driven : Float := Params.Ambient_Drive + Event.Gain * Params.Fore_Attn;
         begin
            case Event.Motif is
               when Drone =>
                  --  82 Hz was below the passband of most laptop/phone
                  --  speakers; lift the bed into the range where it is heard.
                  M.Ambient.Target_Freq := 128.0;
                  Driven := Driven * 1.00;
               when Hum =>
                  M.Ambient.Target_Freq := 165.0;
                  Driven := Driven * 0.90;
               when Pad =>
                  M.Ambient.Target_Freq := 210.0;
                  Driven := Driven * 0.75;
               when others =>
                  null;
            end case;

            if Driven > M.Ambient.Level then
               M.Ambient.Level := Driven;
            else
               M.Ambient.Level := M.Ambient.Level + (Driven - M.Ambient.Level) * 0.30;
            end if;

            --  level = drive * Ambient_Max, capped at Ambient_Max.
            M.Ambient.Level := M.Ambient.Level * Params.Ambient_Max;

            if M.Ambient.Level > Params.Ambient_Max then
               M.Ambient.Level := Params.Ambient_Max;
            end if;
         end;
      end if;
   end Add_Event;

   --  Soft-knee limiter applied to the final mix.
   --
   --  Exactly linear for |S| <= Knee, so the sparse single-voice case --
   --  the one that already sounded right -- is untouched.  Above the knee
   --  it compresses smoothly and asymptotes to +/-1.0, so a dense
   --  multi-voice sum is folded down instead of hard-clipped into a square
   --  wave (the "overmodulated" sound under the default multi-source run,
   --  where cpu + system + net + x11 stack many voices at once).
   --
   --  The curve is C1-continuous at the knee: f(Knee) = Knee and
   --  f'(Knee) = 1, so there is no audible discontinuity when a sample
   --  crosses the threshold.  Below the knee the function is a pure
   --  passthrough (a single comparison, no transcendental), so the common
   --  sparse path is free; only dense samples pay for the Exp.
   function Soft_Limit (S : Float) return Float is
      Abs_S : constant Float := (if S < 0.0 then -S else S);
      Knee  : constant Float := 0.7;
   begin
      if Abs_S <= Knee then
         return S;
      end if;
      declare
         Magnitude : constant Float :=
           Knee + (1.0 - Knee) *
             (1.0 - Ada.Numerics.Elementary_Functions.Exp
               (-(Abs_S - Knee) / (1.0 - Knee)));
      begin
         return (if S < 0.0 then -Magnitude else Magnitude);
      end;
   end Soft_Limit;

   procedure Render_Chunk
     (M      : in out Mixer_State;
      Output : out Sample_Buffer;
      Params : Mix_Parameters)
   is
      use type Positive;
      use type Natural;
      Frames      : constant Positive := Output'Length;
      Rate_F      : constant Float := 44_100.0;
      Decay_Ps    : constant Float := Per_Sample_Decay (Params.Ambient_Decay);
      Amb_Step    : constant Float :=
        (if M.Ambient.Target_Freq /= 0.0
         then Two_Pi * M.Ambient.Target_Freq / Rate_F
         else 0.0);
      --  Smooth frequency transition per sample (0.10 per 50 ms snapshot
      --  => per-sample factor)
      Freq_Smooth : constant Float :=
        1.0 - Ada.Numerics.Elementary_Functions.Exp
          (Ada.Numerics.Elementary_Functions.Log (1.0 - 0.10) / 2205.0);
      --  Per-voice phase steps, computed once per chunk.
      Fore_Steps  : array (Voice_Array'Range) of Float;
      Mid_Steps   : array (Voice_Array'Range) of Float;
   begin
      --  Pre-compute phase steps for active voices.
      for V in Voice_Array'Range loop
         if M.Voices (V).Active then
            Fore_Steps (V) := Two_Pi * M.Voices (V).Frequency / Rate_F;
            Mid_Steps  (V) := Two_Pi * M.Voices (V).Mid_Frequency / Rate_F;
         else
            Fore_Steps (V) := 0.0;
            Mid_Steps  (V) := 0.0;
         end if;
      end loop;

      --  1. Clear output.
      Output := (others => 0.0);

      --  2. Advance ambient frequency (smoothing).
      M.Ambient.Current_Freq :=
        M.Ambient.Current_Freq + (M.Ambient.Target_Freq - M.Ambient.Current_Freq) * Freq_Smooth;

      --  3. Render each frame.
      for I in 1 .. Frames loop
         declare
            Sample : Float := 0.0;
         begin
            --  Ambient contribution (phase advanced per-sample, inline).
            if M.Ambient.Level > 0.001 then
               Sample := Sample +
                 Ada.Numerics.Elementary_Functions.Sin (M.Ambient.Phase) * M.Ambient.Level;
               M.Ambient.Phase := M.Ambient.Phase + Amb_Step;
               if M.Ambient.Phase > Two_Pi then
                  M.Ambient.Phase := M.Ambient.Phase - Two_Pi;
               end if;
               M.Ambient.Level := M.Ambient.Level * Decay_Ps;
               if M.Ambient.Level < 0.001 then
                  M.Ambient.Level := 0.0;
               end if;
            end if;

            --  Active voices (phase advanced per-sample, inline).
            --  The envelope is evaluated at the voice's absolute sample index
            --  (Frame + I - 1) so it ramps correctly across chunk boundaries;
            --  Frame is advanced once per chunk below.
            for V in Voice_Array'Range loop
               if M.Voices (V).Active then
                  declare
                     Abs_Frame : constant Natural := M.Voices (V).Frame + I - 1;
                     Env  : constant Float :=
                       Envelope (Abs_Frame, M.Voices (V).Total_Frames,
                                M.Voices (V).Is_Background);
                     Fore : constant Float :=
                       Ada.Numerics.Elementary_Functions.Sin (M.Voices (V).Fore_Phase)
                       * M.Voices (V).Gain * Env * M.Voices (V).Fore_Attn;
                     Mid  : constant Float :=
                       Ada.Numerics.Elementary_Functions.Sin (M.Voices (V).Mid_Phase)
                       * M.Voices (V).Gain * Env * M.Voices (V).Mid_Blend;
                  begin
                     Sample := Sample + Fore + Mid;
                     --  Advance phases for the next sample.
                     M.Voices (V).Fore_Phase := M.Voices (V).Fore_Phase + Fore_Steps (V);
                     if M.Voices (V).Fore_Phase > Two_Pi then
                        M.Voices (V).Fore_Phase := M.Voices (V).Fore_Phase - Two_Pi;
                     end if;
                     M.Voices (V).Mid_Phase := M.Voices (V).Mid_Phase + Mid_Steps (V);
                     if M.Voices (V).Mid_Phase > Two_Pi then
                        M.Voices (V).Mid_Phase := M.Voices (V).Mid_Phase - Two_Pi;
                     end if;
                  end;
               end if;
            end loop;

            --  6. Soft-limit the mix to [-1.0, 1.0].  Linear up to the
            --  knee (0.7), then smooth compression, so a dense multi-voice
            --  sum is folded down rather than hard-clipped into a square
            --  wave.  See Soft_Limit.
            Sample := Soft_Limit (Sample);

            Output (I) := Sample;
         end;
      end loop;

      --  7. Bus normalization: a solo note peaks around its own gain (~0.85),
      --  below the ceiling, so it is left untouched.  When many voices overlap
      --  the sum peaks high; scaling the chunk to the ceiling keeps an overlap
      --  at the *same* loudness as a solo note instead of louder.  This is the
      --  fix for "overlapping sounds are significantly louder".
      declare
         Peak      : Float := 0.0;
         Ceiling   : constant Float := 0.95;
      begin
         for I in Output'Range loop
            declare
               A : constant Float := (if Output (I) < 0.0 then -Output (I) else Output (I));
            begin
               if A > Peak then
                  Peak := A;
               end if;
            end;
         end loop;

         if Peak > Ceiling then
            declare
               Scale : constant Float := Ceiling / Peak;
            begin
               for I in Output'Range loop
                  Output (I) := Output (I) * Scale;
               end loop;
            end;
         end if;
      end;

      --  4. Advance frame positions.
      --  5. Retire completed voices.
      for V in Voice_Array'Range loop
         if M.Voices (V).Active then
            M.Voices (V).Frame := M.Voices (V).Frame + Frames;
            if M.Voices (V).Frame >= M.Voices (V).Total_Frames then
               M.Voices (V).Active := False;
               M.Voices (V).Sequence := 0;
            end if;
         end if;
      end loop;
   end Render_Chunk;

   function Active_Voice_Count (M : Mixer_State) return Natural is
      Count : Natural := 0;
   begin
      for V in Voice_Array'Range loop
         if M.Voices (V).Active then
            Count := Count + 1;
         end if;
      end loop;
      return Count;
   end Active_Voice_Count;

   function Is_Busy (M : Mixer_State) return Boolean is
   begin
      if Active_Voice_Count (M) > 0 then
         return True;
      end if;
      --  Same threshold as the ambient rendering gate in Render_Chunk.
      return M.Ambient.Level > 0.001;
   end Is_Busy;
end Beep.Audio.Mixer;
