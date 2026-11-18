%% EV Fleet Integration Project
% OpenDSS validation of GA-coordinated EV charging
% IEEE 13-node feeder
%
% This script runs 48 snapshot power flows for:
%   1) baseline feeder without EV loads
%   2) feeder with the GA-coordinated EV charging schedule
%
% IMPORTANT:
% The feeder's original loads remain at their compiled static values.
% This is a 48-point EV schedule validation, NOT a full native 48-hour
% daily-load-shape simulation. For a true time-varying feeder, the original
% loads must have verified LoadShape objects and OpenDSS Daily mode must be
% configured consistently.
%
% Inputs:
%   IEEE13Nodeckt.dss and its referenced files
%   result/coordinated_ev_schedule_GA.csv
%
% Outputs:
%   result/opendss_baseline_vs_GA_48h.csv
%   result/opendss_baseline_vs_GA_demand.png
%   result/opendss_baseline_vs_GA_voltage.png

clear;
clc;
close all;

%% 1. CONFIGURATION -- EDIT THESE PATHS IF NEEDED
projectDir = 'C:\Users\Lenovo\Desktop\Project';
masterFile = fullfile(projectDir, 'IEEE13Nodeckt.dss');
resultsDir = fullfile(projectDir, 'result');
scheduleFile = fullfile(resultsDir, 'coordinated_ev_schedule_GA.csv');

evBus = '634';
evPhaseVoltage_kV = 0.277;   % 634 is the 480-V LL secondary: 277 V phase-neutral
nEVPerPhase = 25;
charger_kW = 3.3;
maxPhasePower_kW = nEVPerPhase * charger_kW;

if ~isfile(masterFile)
    error('Master DSS file not found: %s\nEdit projectDir/masterFile.', masterFile);
end
if ~isfile(scheduleFile)
    error('GA schedule CSV not found: %s\nRun optimize_ev_ga.m first.', scheduleFile);
end
if ~isfolder(resultsDir)
    [ok, msg] = mkdir(resultsDir);
    if ~ok
        error('Could not create results folder: %s', msg);
    end
end

%% 2. READ AND VALIDATE THE SCHEDULE
S = readtable(scheduleFile);
requiredColumns = {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};
if ~all(ismember(requiredColumns, S.Properties.VariableNames))
    error(['Schedule CSV must contain columns: Hour, Phase1_kW, ' ...
           'Phase2_kW, Phase3_kW.']);
end

hour = S.Hour(:);
evPhasePower = [S.Phase1_kW(:), S.Phase2_kW(:), S.Phase3_kW(:)];
nHours = height(S);

if nHours ~= 48
    error('Expected 48 rows in the GA schedule; found %d.', nHours);
end
if any(~isfinite(hour)) || any(~isfinite(evPhasePower(:)))
    error('The schedule contains NaN or Inf values.');
end
if any(evPhasePower(:) < -1e-8)
    error('The schedule contains negative charging power.');
end
if any(evPhasePower(:) > maxPhasePower_kW + 1e-6)
    error('At least one phase exceeds the aggregate charger limit %.2f kW.', ...
        maxPhasePower_kW);
end
evPhasePower(evPhasePower < 0) = 0;

fprintf('Loaded %d hourly schedule rows.\n', nHours);
fprintf('Peak total EV charging power: %.2f kW\n', max(sum(evPhasePower,2)));

%% 3. START OPENDSS COM ENGINE
fprintf('\nStarting OpenDSS COM engine...\n');
try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error(['Could not create OpenDSS COM object. Confirm OpenDSS is ' ...
        'installed and its COM server is registered.\n%s'], ME.message);
end
startOK = DSSObj.Start(0);
if ~startOK
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end
cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj)); %#ok<NASGU>
txt = DSSObj.Text;

%% 4. COMPILE FEEDER
txt.Command = ['Compile "' masterFile '"'];
ckt = DSSObj.ActiveCircuit;
if isempty(ckt.Name)
    error('No active circuit after compiling %s.', masterFile);
end
fprintf('Loaded circuit: %s\n', ckt.Name);

%% 5. CREATE THREE EV LOADS AT BUS 634
% One single-phase, phase-to-neutral load on each phase.
% Existing feeder loads are retained.
for p = 1:3
    cmd = sprintf(['New Load.EVPhase%d phases=1 bus1=%s.%d ' ...
        'conn=wye model=1 kV=%.6f kW=0 kvar=0'], ...
        p, evBus, p, evPhaseVoltage_kV);
    txt.Command = cmd;
end

%% 6. PREALLOCATE ARRAYS
baselineKW = nan(nHours,1);
baselineKvar = nan(nHours,1);
baselineMinV = nan(nHours,1);
baselineMaxV = nan(nHours,1);
baselineConverged = false(nHours,1);

coordinatedKW = nan(nHours,1);
coordinatedKvar = nan(nHours,1);
coordinatedMinV = nan(nHours,1);
coordinatedMaxV = nan(nHours,1);
coordinatedConverged = false(nHours,1);

%% 7. BASELINE: 48 SNAPSHOTS WITH EV LOADS SET TO ZERO
fprintf('\nRunning baseline power flows...\n');
for p = 1:3
    txt.Command = sprintf('Edit Load.EVPhase%d kW=0 kvar=0', p);
end

for h = 1:nHours
    txt.Command = 'Set Mode=Snapshot';
    ckt.Solution.Solve;
    if ~ckt.Solution.Converged
        warning('Baseline power flow did not converge at schedule row %d (hour %.2f).', h, hour(h));
        continue;
    end
    baselineConverged(h) = true;
    [baselineKW(h), baselineKvar(h)] = getFeederPower(ckt);
    [baselineMinV(h), baselineMaxV(h)] = getVoltageExtremes(ckt);
end

%% 8. COORDINATED CASE: APPLY THE GA SCHEDULE
fprintf('Running GA-coordinated power flows...\n');
for h = 1:nHours
    for p = 1:3
        txt.Command = sprintf('Edit Load.EVPhase%d kW=%.8f kvar=0', ...
            p, evPhasePower(h,p));
    end

    txt.Command = 'Set Mode=Snapshot';
    ckt.Solution.Solve;
    if ~ckt.Solution.Converged
        warning('Coordinated power flow did not converge at schedule row %d (hour %.2f).', h, hour(h));
        continue;
    end
    coordinatedConverged(h) = true;
    [coordinatedKW(h), coordinatedKvar(h)] = getFeederPower(ckt);
    [coordinatedMinV(h), coordinatedMaxV(h)] = getVoltageExtremes(ckt);

    fprintf('Row %02d / %02d | EV = %.2f kW | feeder = %.2f kW | Vmin = %.4f pu\n', ...
        h, nHours, sum(evPhasePower(h,:)), coordinatedKW(h), coordinatedMinV(h));
end

%% 9. SAVE RESULTS
totalEV = sum(evPhasePower,2);
resultsTable = table(hour, ...
    evPhasePower(:,1), evPhasePower(:,2), evPhasePower(:,3), totalEV, ...
    baselineKW, baselineKvar, baselineMinV, baselineMaxV, baselineConverged, ...
    coordinatedKW, coordinatedKvar, coordinatedMinV, coordinatedMaxV, coordinatedConverged, ...
    'VariableNames', {'Hour','EV_Phase1_kW','EV_Phase2_kW','EV_Phase3_kW', ...
    'Total_EV_kW','Baseline_Feeder_kW','Baseline_Feeder_kvar', ...
    'Baseline_MinVoltage_pu','Baseline_MaxVoltage_pu','Baseline_Converged', ...
    'GA_Feeder_kW','GA_Feeder_kvar','GA_MinVoltage_pu','GA_MaxVoltage_pu', ...
    'GA_Converged'});

outputCSV = fullfile(resultsDir, 'opendss_baseline_vs_GA_48h.csv');
writetable(resultsTable, outputCSV);
fprintf('\nResults CSV saved: %s\n', outputCSV);

%% 10. PLOT BASELINE VS COORDINATED FEEDER POWER
figure('Name','OpenDSS Baseline vs GA Feeder Power');
plot(hour, baselineKW, 'o-', 'LineWidth', 1.2);
hold on;
plot(hour, coordinatedKW, 's-', 'LineWidth', 1.2);
xlabel('Schedule hour');
ylabel('Feeder real-power magnitude (kW)');
title('OpenDSS Feeder Power: Baseline vs GA-Coordinated EV Charging');
legend('Baseline (no EVs)','GA-coordinated EVs','Location','best');
grid on;
xlim([min(hour), max(hour)]);
saveas(gcf, fullfile(resultsDir, 'opendss_baseline_vs_GA_demand.png'));

%% 11. PLOT VOLTAGE EXTREMES
figure('Name','OpenDSS Baseline vs GA Voltage');
plot(hour, baselineMinV, 'o-', 'LineWidth', 1.2);
hold on;
plot(hour, coordinatedMinV, 's-', 'LineWidth', 1.2);
plot(hour, baselineMaxV, 'o--', 'LineWidth', 1.0);
plot(hour, coordinatedMaxV, 's--', 'LineWidth', 1.0);
yline(1.0, ':', '1.0 p.u.');
yline(0.95, '--', '0.95 p.u.');
yline(1.05, '--', '1.05 p.u.');
xlabel('Schedule hour');
ylabel('Phase-node voltage (p.u.)');
title('OpenDSS Voltage Extremes: Baseline vs GA');
legend('Baseline minimum','GA minimum','Baseline maximum','GA maximum', ...
    '1.00 p.u.','0.95 p.u.','1.05 p.u.','Location','best');
grid on;
xlim([min(hour), max(hour)]);
saveas(gcf, fullfile(resultsDir, 'opendss_baseline_vs_GA_voltage.png'));

%% 12. SUMMARY
fprintf('\n============================================\n');
fprintf('OPEN DSS BASELINE / GA VALIDATION SUMMARY\n');
fprintf('============================================\n');
fprintf('Baseline converged: %d / %d\n', sum(baselineConverged), nHours);
fprintf('GA case converged:  %d / %d\n', sum(coordinatedConverged), nHours);

validBase = baselineKW(isfinite(baselineKW));
validGA = coordinatedKW(isfinite(coordinatedKW));
validMinGA = coordinatedMinV(isfinite(coordinatedMinV));
validMaxGA = coordinatedMaxV(isfinite(coordinatedMaxV));

if ~isempty(validBase)
    fprintf('Baseline peak feeder power: %.3f kW\n', max(validBase));
end
if ~isempty(validGA)
    fprintf('GA peak feeder power:       %.3f kW\n', max(validGA));
end
if ~isempty(validBase) && ~isempty(validGA)
    peakReduction = 100 * (max(validBase)-max(validGA)) / max(validBase);
    fprintf('Peak change vs baseline:    %.3f %%\n', peakReduction);
    fprintf('Note: negative reduction means the GA case has a higher peak.\n');
end
if ~isempty(validMinGA)
    fprintf('Lowest GA phase-node voltage: %.5f p.u.\n', min(validMinGA));
end
if ~isempty(validMaxGA)
    fprintf('Highest GA phase-node voltage: %.5f p.u.\n', max(validMaxGA));
end
fprintf('\nSaved:\n%s\n%s\n%s\n', outputCSV, ...
    fullfile(resultsDir,'opendss_baseline_vs_GA_demand.png'), ...
    fullfile(resultsDir,'opendss_baseline_vs_GA_voltage.png'));
fprintf(['\nMODEL SCOPE: Original feeder loads are static in this script; ' ...
    'only EV charging changes with schedule hour. This is not yet a native ' ...
    'daily-load-shape simulation.\n']);

%% LOCAL FUNCTIONS
function [pKW, qKvar] = getFeederPower(ckt)
    pKW = NaN;
    qKvar = NaN;
    totalPower = double(ckt.TotalPower(:));
    if numel(totalPower) >= 2 && all(isfinite(totalPower(1:2)))
        % OpenDSS convention may report power into the circuit as negative.
        % Magnitude is used here for a consistent demand comparison.
        pKW = abs(totalPower(1));
        qKvar = abs(totalPower(2));
    end
end

function [vMin, vMax] = getVoltageExtremes(ckt)
    vMin = NaN;
    vMax = NaN;
    busNames = string(ckt.AllBusNames(:));
    puValues = [];

    for k = 1:numel(busNames)
        ckt.SetActiveBus(char(busNames(k)));
        activeBus = ckt.ActiveBus;
        nodes = double(activeBus.Nodes(:));
        vmAngle = double(activeBus.VMagAngle(:));

        if isempty(nodes) || isempty(vmAngle)
            continue;
        end

        vm = vmAngle(1:2:end);
        n = min(numel(nodes), numel(vm));
        nodes = nodes(1:n);
        vm = vm(1:n);

        % kVBase is used as the bus base voltage in kV. For this feeder's
        % phase-node voltage reporting, divide phase-node magnitudes by
        % the corresponding phase-to-neutral base in volts.
        baseKV = double(activeBus.kVBase);
        if isempty(baseKV) || ~isscalar(baseKV) || ~isfinite(baseKV) || baseKV <= 0
            continue;
        end

        phaseMask = nodes >= 1 & nodes <= 3;
        if ~any(phaseMask)
            continue;
        end

        nodePU = vm(phaseMask) ./ (baseKV * 1000);
        nodePU = nodePU(isfinite(nodePU) & nodePU > 0);
        puValues = [puValues; nodePU(:)]; %#ok<AGROW>
    end

    if ~isempty(puValues)
        vMin = min(puValues);
        vMax = max(puValues);
    end
end

function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end
