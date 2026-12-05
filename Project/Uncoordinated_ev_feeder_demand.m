%% EV Fleet Integration Project
% Uncoordinated EV Charging on IEEE 13-Bus Feeder
% MATLAB + OpenDSS
%
% uncoordinated_ev_feeder_demand.m  (replaces uncoordinated_ev.m; same fleet,
% same schedule, plus whole-feeder demand graphs)
%
% - 75 EVs, 48-hour horizon, EVs at bus 634 phases 1, 2, 3
% - Immediate charging at 3.3 kW
% - Existing feeder loads are preserved
%
% NEW IN THIS VERSION
%   - The whole-feeder demand (kW at the substation) is plotted for:
%       * no EVs (baseline)
%       * uncoordinated EV charging
%     with the EV charging demand on a right-hand axis so it stays visible.
%   - useBaselineLoadShape = true applies the hourly LoadMultiplier from
%     baseline_24h.csv (Set LoadMult), so the feeder demand follows the real
%     daily profile instead of staying flat. EV loads use status=fixed so
%     OpenDSS does not scale them. Set it to false to get the old static
%     feeder behaviour.
%   - Voltages are read with Circuit.AllBusVmagPu (phase nodes 1-3 only).
%   - FLEET SCALE OPTION (same meaning as in the GA / sweep scripts):
%     fleetScale = k makes every EV record a group of k identical EVs
%     (energy x k, charger limit 3.3 kW x k), so 75 records x 10 = 750 EVs.
%     evBuses / evBusShare choose where the EV load is connected: {'634'} is
%     the paper's single-bus case; use {'634','671','675','692'} with
%     [0.25 0.25 0.25 0.25] to match the scaled GA/OpenDSS scripts.
%     For fleetScale > 1 the base files ev_fleet_energy_validation.csv and
%     uncoordinated_ev_schedule_48h.csv are NOT touched; scaled copies are
%     written with the suffix _x<k> (the schedule copy equals what
%     optimize_ev_ga_scaled.m writes).
%   - Existing result files are NOT overwritten by the changed outputs:
%     the results CSV and the demand/voltage plots carry the suffix _feeder.
%     The fleet CSV and the schedule CSV are regenerated unchanged (rng 41).

clear;
clc;
close all;

%% 1. CONFIGURATION

masterFile = ...
    'C:\Users\Lenovo\Desktop\Project\IEEE13Nodeckt.dss';

resultsDir = ...
    'C:\Users\Lenovo\Desktop\Project\result';

baselineFile = fullfile(resultsDir,'baseline_24h.csv');
useBaselineLoadShape = true;

nEV = 75;
nHours = 48;
nPhases = 3;
dt = 1;

evChargeKW = 3.3;
batteryKWh = 24;
rangeKm = 315;

minSOC = 0.20;
maxSOC = 1.00;

% ---- FLEET SCALE AND EV PLACEMENT OPTIONS ----
% fleetScale = 25;                 % 1 = original 75 EVs; 10 -> 750 EVs; 20 -> 1500 EVs
evBuses    = {'634'};           % e.g. {'634','671','675','692'} for scaled runs
evBusShare = 1;                 % fraction of EV power per bus; must sum to 1
% ----------------------------------------------

if fleetScale == 1
    sfx = '';
else
    sfx = sprintf('_x%d',fleetScale);
end
capGroup = evChargeKW*fleetScale;   % charger limit of one record (group)

rng(41);

if ~isfile(masterFile)
    error('IEEE 13-bus master file not found. Check the path.');
end

if fleetScale < 1 || fleetScale ~= round(fleetScale)
    error('fleetScale must be a positive integer.');
end

if numel(evBusShare) ~= numel(evBuses) || abs(sum(evBusShare)-1) > 1e-9
    error('evBusShare must have one entry per bus and sum to 1.');
end

if ~isfolder(resultsDir)
    [ok,msg] = mkdir(resultsDir);
    if ~ok
        error('Cannot create results folder: %s',msg);
    end
end

%% 2. GENERATE EV FLEET

% Arrival during the first evening, approximately 18:00.
arrival = round(18 + 2*randn(nEV,1));
arrival = min(max(arrival,0),23);

% Departure occurs the next morning.
departureClock = round(8 + 1.5*randn(nEV,1));
departureClock = min(max(departureClock,0),12);
departure = 24 + departureClock;

% Daily travel distance follows a lognormal distribution.
distanceKm = lognrnd(log(35),0.55,nEV,1);

energyPerKm = batteryKWh/rangeKm;
travelEnergy = min(distanceKm*energyPerKm,batteryKWh);

% Initial battery energy.
initialSOC = minSOC + (0.80-minSOC)*rand(nEV,1);
initialEnergy = initialSOC*batteryKWh;

% Required battery energy after accounting for travel.
targetEnergy = min(batteryKWh, ...
    max(minSOC*batteryKWh,initialEnergy+travelEnergy));

%% 3. CREATE UNCOORDINATED CHARGING SCHEDULE

% Positive schedule values mean EV charging demand.
% Rows represent hours 0-47; columns represent phases 1-3.

evSchedule = zeros(nHours,nPhases);
energyDelivered = zeros(nEV,1);
energyRemainingAtDeparture = zeros(nEV,1);

for i = 1:nEV

    phase = mod(i-1,nPhases)+1;

    % A record stands for fleetScale identical EVs.
    remaining = max(0,targetEnergy(i)-initialEnergy(i))*fleetScale;

    for h = 0:nHours-1

        % Connected from evening arrival until next-day departure.
        connected = (h >= arrival(i)) && ...
                    (h < departure(i));

        if connected && remaining > 1e-8

            p = min(capGroup,remaining/dt);

            evSchedule(h+1,phase) = ...
                evSchedule(h+1,phase)+p;

            delivered = p*dt;

            remaining = max(0,remaining-delivered);
            energyDelivered(i) = ...
                energyDelivered(i)+delivered;

        end

    end

    energyRemainingAtDeparture(i) = remaining;

end

%% 4. VALIDATE THE EV SCHEDULE

requestedEnergy = sum(max(0,targetEnergy-initialEnergy))*fleetScale;
scheduledEnergy = sum(energyDelivered);
unmetEnergy = sum(energyRemainingAtDeparture);

fprintf('\nEV SCHEDULE VALIDATION\n');
fprintf('----------------------\n');
fprintf('Fleet records: %d x fleetScale %d = %d EVs\n',nEV,fleetScale,nEV*fleetScale);
fprintf('Requested energy: %.2f kWh\n',requestedEnergy);
fprintf('Scheduled energy: %.2f kWh\n',scheduledEnergy);
fprintf('Unmet energy at departure: %.2f kWh\n',unmetEnergy);
fprintf('Maximum aggregate EV demand: %.2f kW\n', ...
    max(sum(evSchedule,2)));

%% 5. PLOT THE 48-HOUR EV SCHEDULE

hour = (0:nHours-1)';
evTotal = sum(evSchedule,2);

figure('Name','48-Hour EV Charging Schedule');

plot(hour,evTotal,'o-','LineWidth',1.4);

xlabel('Hour index');
ylabel('EV charging demand (kW)');
title(sprintf('Uncoordinated EV Charging Schedule (%d EVs)',nEV*fleetScale));

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    ['uncoordinated_ev_schedule_48h' sfx '.png']));

%% 6. HOURLY LOAD MULTIPLIERS FOR THE FEEDER'S OWN LOADS

if useBaselineLoadShape
    if ~isfile(baselineFile)
        error(['Baseline file not found: %s' newline ...
            'Set useBaselineLoadShape = false to use static feeder loads.'], ...
            baselineFile);
    end
    B = readtable(baselineFile);
    if ~all(ismember({'Hour','LoadMultiplier'},B.Properties.VariableNames))
        error('baseline_24h.csv must contain Hour and LoadMultiplier.');
    end
    [bh,bo] = sort(double(B.Hour(:)));
    if ~isequal(bh',0:23)
        error('baseline_24h.csv must contain Hour = 0..23 once each.');
    end
    loadMult24 = double(B.LoadMultiplier(bo));
    if ismember('Feeder_kW',B.Properties.VariableNames)
        csvFeederKW = double(B.Feeder_kW(bo));
    else
        csvFeederKW = [];
    end
else
    loadMult24 = ones(24,1);
    csvFeederKW = [];
end

% Hour h (0-47) uses the multiplier of hour mod(h,24).
loadMult48 = loadMult24(mod(hour,24)+1);

%% 7. START OPENDSS

fprintf('\nStarting OpenDSS...\n');

try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error('Could not create OpenDSS COM object: %s',ME.message);
end

if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end

cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj)); %#ok<NASGU>

txt = DSSObj.Text;

%% 8. COMPILE FEEDER AND ADD SEPARATE EV LOADS AT BUS 634

txt.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;

if isempty(ckt.Name)
    error('No active circuit after compilation.');
end

fprintf('Circuit loaded: %s\n',ckt.Name);

% Do not edit or replace the existing loads 634a, 634b, or 634c.
% Add separate EV loads (one single-phase load per phase per EV bus).
% kV is the bus phase-to-neutral base read from the circuit.
% status=fixed: the EV loads are NOT scaled by Set LoadMult.

allBuses = lower(string(ckt.AllBusNames(:)));

for b = 1:numel(evBuses)

    if ~any(allBuses == lower(string(evBuses{b})))
        error('Bus %s not found in the circuit.',evBuses{b});
    end

    ckt.SetActiveBus(evBuses{b});
    kv = double(ckt.ActiveBus.kVBase);

    if ~isfinite(kv) || kv <= 0
        error('Could not read kVBase of bus %s.',evBuses{b});
    end

    fprintf('EV bus %s: %.4f kV phase-to-neutral, share %.2f\n', ...
        evBuses{b},kv,evBusShare(b));

    for p = 1:nPhases

        command = sprintf( ...
            ['New Load.EV_%s_P%d phases=1 bus1=%s.%d ' ...
             'conn=wye model=1 kV=%.6f kW=0 kvar=0 status=fixed'], ...
             evBuses{b},p,evBuses{b},p,kv);

        txt.Command = command;

    end

end

txt.Command = 'Set Mode=Snapshot';
txt.Command = 'Set LoadMult=1';
ckt.Solution.Solve;

phaseMask = get_phase_node_mask(ckt);

%% 9. RUN THE 48-HOUR FEEDER SIMULATION (BASELINE AND WITH EVs)

baseKW = nan(nHours,1);
baseKvar = nan(nHours,1);
baseMinV = nan(nHours,1);
baseMaxV = nan(nHours,1);

feederKW = nan(nHours,1);
feederKvar = nan(nHours,1);
minVoltagePU = nan(nHours,1);
maxVoltagePU = nan(nHours,1);

for h = 1:nHours

    % --- Case 1: no EVs (baseline) ---
    [baseKW(h),baseKvar(h),baseMinV(h),baseMaxV(h),okBase] = ...
        solve_feeder_hour(txt,ckt,loadMult48(h),zeros(1,nPhases),phaseMask,evBuses,evBusShare);

    if ~okBase
        warning('Baseline power flow did not converge at hour %d.',h-1);
    end

    % --- Case 2: uncoordinated EV charging ---
    [feederKW(h),feederKvar(h),minVoltagePU(h),maxVoltagePU(h),okEV] = ...
        solve_feeder_hour(txt,ckt,loadMult48(h),evSchedule(h,:),phaseMask,evBuses,evBusShare);

    if ~okEV
        warning('Power flow with EVs did not converge at hour %d.',h-1);
    end

    fprintf(['Hour %02d: EV = %.2f kW, feeder (no EV) = %.2f kW, ' ...
        'feeder (with EV) = %.2f kW\n'], ...
        h-1,evTotal(h),baseKW(h),feederKW(h));

end

txt.Command = 'Set LoadMult=1';

% Self-check: the no-EV run should reproduce baseline_24h.csv.
if useBaselineLoadShape && ~isempty(csvFeederKW)
    d = max(abs(baseKW(1:24)-csvFeederKW),[],'omitnan');
    fprintf('\nCheck: no-EV feeder kW vs baseline_24h.csv, max |diff| = %.3f kW', d);
    if d <= 1.0
        fprintf('  -> PASS\n');
    else
        fprintf(['  -> CHECK (baseline_24h.csv was probably produced ' ...
            'with a different load setting)\n']);
    end
end

%% 10. CREATE RESULTS TABLE

resultsTable = table( ...
    hour, ...
    evTotal, ...
    feederKW, ...
    feederKvar, ...
    minVoltagePU, ...
    maxVoltagePU, ...
    baseKW, ...
    baseMinV, ...
    baseMaxV, ...
    loadMult48, ...
    'VariableNames', { ...
    'Hour', ...
    'EV_Demand_kW', ...
    'Feeder_kW', ...
    'Feeder_kvar', ...
    'MinVoltage_pu', ...
    'MaxVoltage_pu', ...
    'Baseline_Feeder_kW', ...
    'Baseline_MinVoltage_pu', ...
    'Baseline_MaxVoltage_pu', ...
    'LoadMultiplier'});

disp(resultsTable);

%% 11. EXPORT RESULTS

% New file name: the original uncoordinated_ev_results_48h.csv is untouched.
writetable(resultsTable, ...
    fullfile(resultsDir,['uncoordinated_ev_results_48h_feeder' sfx '.csv']));

scheduleTable = table( ...
    hour, ...
    evSchedule(:,1), ...
    evSchedule(:,2), ...
    evSchedule(:,3), ...
    'VariableNames', ...
    {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'});

% fleetScale = 1: the base file. fleetScale > 1: a scaled copy, base untouched.
writetable(scheduleTable, ...
    fullfile(resultsDir,['uncoordinated_ev_schedule_48h' sfx '.csv']));

fleetTable = table( ...
    (1:nEV)',arrival,departure,distanceKm, ...
    initialSOC,initialEnergy,targetEnergy, ...
    energyDelivered,energyRemainingAtDeparture, ...
    'VariableNames', { ...
    'EV_ID','ArrivalHour','DepartureHour', ...
    'Distance_km','InitialSOC','InitialEnergy_kWh', ...
    'TargetEnergy_kWh','EnergyDelivered_kWh', ...
    'UnmetEnergy_kWh'});

if fleetScale == 1
    writetable(fleetTable, ...
        fullfile(resultsDir,'ev_fleet_energy_validation.csv'));
else
    % EnergyDelivered / Unmet are per record = per group of fleetScale EVs.
    fleetTable.VehiclesRepresented = fleetScale*ones(nEV,1);
    writetable(fleetTable, ...
        fullfile(resultsDir,['ev_fleet_energy_validation' sfx '.csv']));
end

%% 12. PLOT WHOLE-FEEDER DEMAND (LEFT AXIS) AND EV DEMAND (RIGHT AXIS)

if useBaselineLoadShape
    shapeNote = 'feeder loads follow baseline\_24h profile';
else
    shapeNote = 'static feeder loads';
end

figure('Name','Whole-Feeder Demand with Uncoordinated EV Charging');

yyaxis left;
plot(hour,baseKW,'k-','LineWidth',1.4);
hold on;
plot(hour,feederKW,'o-','LineWidth',1.4);
ylabel('Whole-feeder demand (kW)');

yyaxis right;
plot(hour,evTotal,'s--','LineWidth',1.2);
ylabel('EV charging demand (kW)');
ylim([0 max(1,1.15*max(evTotal))]);

xlabel('Hour index');
title(sprintf('Whole-Feeder Demand with Uncoordinated EV Charging, %d EVs (%s)', ...
    nEV*fleetScale,shapeNote));

legend('Feeder demand, no EVs','Feeder demand, with EVs', ...
    'EV charging demand (right axis)','Location','best');

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    ['uncoordinated_feeder_demand_48h' sfx '.png']));

%% 13. PLOT VOLTAGE EXTREMES

figure('Name','48-Hour Voltage Extremes');

plot(hour,baseMinV,'k-','LineWidth',1.2);
hold on;
plot(hour,minVoltagePU,'o-','LineWidth',1.4);
plot(hour,baseMaxV,'k--','LineWidth',1.2);
plot(hour,maxVoltagePU,'s-','LineWidth',1.4);
yline(1,':','1.0 p.u.');

xlabel('Hour index');
ylabel('Voltage (p.u.)');
title(sprintf('Voltage Extremes: No EVs vs Uncoordinated EV Charging, %d EVs',nEV*fleetScale));

legend('Minimum, no EVs','Minimum, with EVs', ...
    'Maximum, no EVs','Maximum, with EVs','1.0 p.u.', ...
    'Location','best');

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    ['uncoordinated_ev_voltage_48h_feeder' sfx '.png']));

%% 14. COMPLETION SUMMARY

fprintf('\n====================================\n');
fprintf('UNCOORDINATED EV SIMULATION FINISHED\n');
fprintf('====================================\n');
fprintf('Results folder: %s\n',resultsDir);
fprintf('EVs represented: %d (fleetScale %d)\n',nEV*fleetScale,fleetScale);
fprintf('EV energy requested: %.2f kWh\n',requestedEnergy);
fprintf('EV energy delivered: %.2f kWh\n',scheduledEnergy);
fprintf('Unmet energy: %.2f kWh\n',unmetEnergy);
fprintf('Peak feeder demand, no EVs:   %.2f kW\n',max(baseKW));
fprintf('Peak feeder demand, with EVs: %.2f kW\n',max(feederKW));

if unmetEnergy > 1e-6
    fprintf(['WARNING: Some EVs did not receive their ' ...
        'requested energy before departure.\n']);
end

%% LOCAL FUNCTION: PHASE-NODE MASK (NODES 1-3) FOR AllBusVmagPu

function mask = get_phase_node_mask(ckt)
    names = string(ckt.AllNodeNames(:));
    nodeNum = nan(numel(names),1);
    for k = 1:numel(names)
        s = char(names(k));
        d = find(s == '.',1,'last');
        if ~isempty(d)
            nodeNum(k) = str2double(s(d+1:end));
        end
    end
    mask = nodeNum >= 1 & nodeNum <= 3;
    if numel(mask) ~= numel(ckt.AllBusVmagPu)
        error('AllNodeNames and AllBusVmagPu have different lengths.');
    end
end

%% LOCAL FUNCTION: SET LOAD LEVEL AND EV POWER, SOLVE, READ RESULTS

function [kw,kvar,vmin,vmax,ok] = solve_feeder_hour(txt,ckt,loadMult,evKW,phaseMask,evBuses,evShare)

    kw = NaN; kvar = NaN; vmin = NaN; vmax = NaN;

    txt.Command = sprintf('Set LoadMult=%.8f',loadMult);

    for b = 1:numel(evBuses)
        for p = 1:numel(evKW)
            txt.Command = sprintf('Edit Load.EV_%s_P%d kW=%.8f kvar=0', ...
                evBuses{b},p,evKW(p)*evShare(b));
        end
    end

    ckt.Solution.Solve;

    ok = logical(ckt.Solution.Converged);
    if ~ok
        return;
    end

    % Total real and reactive power supplied to the feeder.
    % Magnitude is used: OpenDSS reports power taken from sources as negative.
    totalPower = double(ckt.TotalPower(:));
    if numel(totalPower) >= 2
        kw = abs(totalPower(1));
        kvar = abs(totalPower(2));
    end

    % Phase-node voltages in per unit.
    vpu = double(ckt.AllBusVmagPu(:));
    vv = vpu(phaseMask);
    vv = vv(isfinite(vv) & vv > 0);
    if ~isempty(vv)
        vmin = min(vv);
        vmax = max(vv);
    end
end

%% CLEANUP FUNCTION

function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end