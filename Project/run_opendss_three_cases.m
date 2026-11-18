%% EV Fleet Integration Project
% run_opendss_three_cases.m   (NEW FILE - does not replace the old OpenDSS scripts)
%
% Applies three cases to the IEEE 13-node feeder in OpenDSS and compares ACTUAL
% power-flow results:
%   1) Baseline          : no EV load
%   2) Uncoordinated     : uncoordinated_ev_schedule_48h.csv
%   3) GA coordinated    : coordinated_ev_schedule_GA_hourly.csv
%
% What is different from run_coordinated_opendss(_corrected).m
%   - The feeder's original loads follow baseline_24h.csv's LoadMultiplier
%     (Set LoadMult), hour-by-hour. The old scripts left the feeder static, so
%     their "baseline" was a flat line that could not be compared with the
%     GA's estimated load.
%   - The EV loads are created with status=fixed so OpenDSS does NOT scale
%     them by LoadMult (EV kW applied = scheduled kW).
%   - All three cases use the identical code path and hour convention.
%   - Voltages are read with Circuit.AllBusVmagPu / AllNodeNames (per unit on
%     each bus's own base) and only phase nodes 1-3 are used.
%   - Built-in self-checks:
%       (a) no-EV OpenDSS feeder kW and min/max voltage vs baseline_24h.csv
%       (b) feeder-power increase caused by EVs vs scheduled EV kW
%   - A second, "periodic24" evaluation folds hours 24-47 onto 0-23 (same
%     fleet every day), matching objectiveMode='periodic24' in the optimiser.
%
% Hour convention: schedule row Hour = h is the slot [h, h+1) and uses
% LoadMultiplier of baseline row mod(h,24).
%
% Scope: snapshot power flows (not OpenDSS Daily mode). Feeder kW from
% Circuit.TotalPower includes network losses.

clear;
clc;
close all;

%% 1. CONFIGURATION
projectDir = 'C:\Users\Lenovo\Desktop\Project';
masterFile = fullfile(projectDir, 'IEEE13Nodeckt.dss');
resultsDir = fullfile(projectDir, 'result');

baselineFile = fullfile(resultsDir, 'baseline_24h.csv');
uncoordFile  = fullfile(resultsDir, 'uncoordinated_ev_schedule_48h.csv');
gaFile       = fullfile(resultsDir, 'coordinated_ev_schedule_GA_hourly.csv');
% To test the old start-time GA instead, use:
% gaFile = fullfile(resultsDir, 'coordinated_ev_schedule_GA.csv');

evBus = '634';
evPhaseVoltage_kV = 0.277;    % 480 V line-to-line secondary -> 277 V phase-neutral
nEVPerPhase = 25;
charger_kW = 3.3;
maxPhasePower_kW = nEVPerPhase * charger_kW;

tolFeederKW = 1.0;            % kW   : baseline reproduction tolerance
tolVoltagePU = 5e-4;          % p.u. : baseline reproduction tolerance

if ~isfile(masterFile),   error('Master DSS file not found: %s', masterFile); end
if ~isfile(baselineFile), error('Baseline CSV not found: %s', baselineFile); end
if ~isfolder(resultsDir)
    [ok, msg] = mkdir(resultsDir);
    if ~ok, error('Cannot create results folder: %s', msg); end
end

%% 2. READ AND VALIDATE INPUTS
B = readtable(baselineFile);
reqB = {'Hour','LoadMultiplier','Feeder_kW'};
if ~all(ismember(reqB, B.Properties.VariableNames))
    error('baseline_24h.csv must contain: %s', strjoin(reqB, ', '));
end
[bh, bo] = sort(double(B.Hour(:)));
if ~isequal(bh', 0:23)
    error('baseline_24h.csv must contain Hour = 0..23 once each.');
end
loadMult24   = double(B.LoadMultiplier(bo));
csvFeederKW  = double(B.Feeder_kW(bo));
hasCsvVolt   = all(ismember({'MinVoltage_pu','MaxVoltage_pu'}, B.Properties.VariableNames));
if hasCsvVolt
    csvMinV = double(B.MinVoltage_pu(bo));
    csvMaxV = double(B.MaxVoltage_pu(bo));
end

[hr, evUnc] = read_ev_schedule(uncoordFile, maxPhasePower_kW);
[hr2, evGA] = read_ev_schedule(gaFile, maxPhasePower_kW);
if ~isequal(hr, hr2)
    error('Schedules use different Hour columns.');
end
nHours = numel(hr);                       % 48
loadMult48 = loadMult24(mod(hr, 24) + 1);
evZero = zeros(nHours, 3);

fprintf('Uncoordinated EV energy: %.4f kWh | GA EV energy: %.4f kWh\n', ...
    sum(evUnc(:)), sum(evGA(:)));
if abs(sum(evUnc(:)) - sum(evGA(:))) > 1e-3 * max(sum(evUnc(:)), 1)
    warning('Uncoordinated and GA schedules deliver different total energy.');
end

% Folded (periodic 24 h) EV power: hours 24-47 added to hours 0-23
evUnc24 = evUnc(1:24, :) + evUnc(25:48, :);
evGA24  = evGA(1:24, :)  + evGA(25:48, :);
evZero24 = zeros(24, 3);

%% 3. START OPENDSS
fprintf('\nStarting OpenDSS COM engine...\n');
try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error('Could not create the OpenDSS COM object: %s', ME.message);
end
if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end
cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj)); %#ok<NASGU>
txt = DSSObj.Text;

txt.Command = ['Compile "' masterFile '"'];
ckt = DSSObj.ActiveCircuit;
if isempty(ckt.Name)
    error('No active circuit after compiling %s.', masterFile);
end
fprintf('Circuit loaded: %s\n', ckt.Name);

txt.Command = 'Set Mode=Snapshot';
txt.Command = 'Set ControlMode=Static';
txt.Command = 'Set MaxControlIter=30';

%% 4. CREATE EV LOADS (one aggregate single-phase load per phase at bus 634)
% status=fixed: not scaled by Set LoadMult.
for p = 1:3
    txt.Command = sprintf(['New Load.EVPhase%d phases=1 bus1=%s.%d conn=wye ' ...
        'model=1 kV=%.6f kW=0 kvar=0 status=fixed'], p, evBus, p, evPhaseVoltage_kV);
end

txt.Command = 'Set LoadMult=1';
ckt.Solution.Solve;
nodeInfo = get_node_info(ckt, evBus);
fprintf('Voltage extraction: %d nodes, %d phase nodes (1-3); bus %s nodes found: %s\n', ...
    numel(nodeInfo.nodeNum), sum(nodeInfo.phaseMask), evBus, mat2str(~isnan(nodeInfo.idxEV)));

%% 5. RUN THE CASES
R48.base = solve_case(txt, ckt, nodeInfo, evZero, loadMult48, 'Baseline 48 h');
R48.unc  = solve_case(txt, ckt, nodeInfo, evUnc,  loadMult48, 'Uncoordinated 48 h');
R48.ga   = solve_case(txt, ckt, nodeInfo, evGA,   loadMult48, 'GA coordinated 48 h');

R24.base = solve_case(txt, ckt, nodeInfo, evZero24, loadMult24, 'Baseline periodic 24 h');
R24.unc  = solve_case(txt, ckt, nodeInfo, evUnc24,  loadMult24, 'Uncoordinated periodic 24 h');
R24.ga   = solve_case(txt, ckt, nodeInfo, evGA24,   loadMult24, 'GA coordinated periodic 24 h');

txt.Command = 'Set LoadMult=1';

%% 6. SELF-CHECKS
fprintf('\n=========== SELF-CHECKS ===========\n');
rowsDay1 = 1:24;
dKW = abs(R48.base.kW(rowsDay1) - csvFeederKW);
fprintf('(a) No-EV OpenDSS vs baseline_24h.csv feeder kW: max |diff| = %.4f kW', max(dKW, [], 'omitnan'));
if max(dKW, [], 'omitnan') <= tolFeederKW
    fprintf('  -> PASS\n');
else
    fprintf('  -> CHECK: baseline_24h.csv was probably produced differently\n');
end
if hasCsvVolt
    dMin = abs(R48.base.vmin(rowsDay1) - csvMinV);
    dMax = abs(R48.base.vmax(rowsDay1) - csvMaxV);
    fprintf('    min-voltage max |diff| = %.5f pu | max-voltage max |diff| = %.5f pu', ...
        max(dMin, [], 'omitnan'), max(dMax, [], 'omitnan'));
    if max(dMin, [], 'omitnan') <= tolVoltagePU && max(dMax, [], 'omitnan') <= tolVoltagePU
        fprintf('  -> PASS\n');
    else
        fprintf('  -> CHECK: voltage extraction differs from the baseline script\n');
    end
end
evByCase = struct('unc', evUnc, 'ga', evGA);
for cs = {'unc', 'ga'}
    nm = cs{1};
    dP = R48.(nm).kW - R48.base.kW;
    evKW = sum(evByCase.(nm), 2);
    act = evKW > 1e-6;
    if any(act)
        fprintf('(b) %s: feeder increase / scheduled EV kW over charging hours = %.3f (expect about 1.00-1.05)\n', ...
            nm, sum(dP(act), 'omitnan') / sum(evKW(act)));
    end
end
fprintf('Converged (48 h)  base/unc/GA: %d/%d/%d of %d\n', sum(R48.base.converged), ...
    sum(R48.unc.converged), sum(R48.ga.converged), nHours);
fprintf('Converged (24 h)  base/unc/GA: %d/%d/%d of 24\n', sum(R24.base.converged), ...
    sum(R24.unc.converged), sum(R24.ga.converged));

%% 7. METRICS TABLE
caseLabels = {'Baseline_noEV'; 'Uncoordinated'; 'GA_coordinated'};
Rs48 = {R48.base, R48.unc, R48.ga};
Rs24 = {R24.base, R24.unc, R24.ga};
Caselist = {}; Mode = {};
Peak = []; Range = []; Sd = []; MinV = []; MaxV = []; MinV634 = []; ConvAll = [];
for m = 1:2
    if m == 1, Rs = Rs48; ml = '48h'; else, Rs = Rs24; ml = 'periodic24h'; end
    for c = 1:3
        r = Rs{c};
        Caselist{end+1,1} = caseLabels{c}; %#ok<SAGROW>
        Mode{end+1,1} = ml;                %#ok<SAGROW>
        Peak(end+1,1)  = max(r.kW);                  %#ok<SAGROW>
        Range(end+1,1) = max(r.kW) - min(r.kW);      %#ok<SAGROW>
        Sd(end+1,1)    = std(r.kW, 'omitnan');       %#ok<SAGROW>
        MinV(end+1,1)  = min(r.vmin);                %#ok<SAGROW>
        MaxV(end+1,1)  = max(r.vmax);                %#ok<SAGROW>
        MinV634(end+1,1) = min(r.v634(:), [], 'omitnan'); %#ok<SAGROW>
        ConvAll(end+1,1) = all(r.converged);         %#ok<SAGROW>
    end
end
PeakVsUnc = nan(size(Peak));  StdVsUnc = nan(size(Peak));
PeakVsBase = nan(size(Peak)); StdVsBase = nan(size(Peak));
for m = 0:1
    rows = m*3 + (1:3);
    PeakVsUnc(rows)  = 100*(Peak(rows) - Peak(rows(2))) / Peak(rows(2));
    StdVsUnc(rows)   = 100*(Sd(rows)   - Sd(rows(2)))   / Sd(rows(2));
    PeakVsBase(rows) = 100*(Peak(rows) - Peak(rows(1))) / Peak(rows(1));
    StdVsBase(rows)  = 100*(Sd(rows)   - Sd(rows(1)))   / Sd(rows(1));
end
metricsTable = table(Caselist, Mode, Peak, Range, Sd, MinV, MaxV, MinV634, ...
    PeakVsUnc, StdVsUnc, PeakVsBase, StdVsBase, logical(ConvAll), ...
    'VariableNames', {'Case','Mode','Peak_kW','Range_kW','Std_kW', ...
    'MinVoltage_pu','MaxVoltage_pu','MinVoltageBus634_pu', ...
    'PeakChangeVsUncoord_pct','StdChangeVsUncoord_pct', ...
    'PeakChangeVsBaseline_pct','StdChangeVsBaseline_pct','AllConverged'});
fprintf('\n=========== OPENDSS RESULTS (verified by power flow) ===========\n');
disp(metricsTable);
fprintf('Std uses MATLAB std (N-1), same as the optimiser summary. Negative %% = lower than the reference case.\n');

%% 8. SAVE CSV FILES
t48 = table(hr, loadMult48, sum(evUnc,2), sum(evGA,2), ...
    R48.base.kW, R48.unc.kW, R48.ga.kW, ...
    R48.base.vmin, R48.unc.vmin, R48.ga.vmin, ...
    R48.base.vmax, R48.unc.vmax, R48.ga.vmax, ...
    R48.base.v634, R48.unc.v634, R48.ga.v634, ...
    R48.base.converged, R48.unc.converged, R48.ga.converged, ...
    'VariableNames', {'Hour','LoadMultiplier','Uncoord_EV_kW','GA_EV_kW', ...
    'Baseline_Feeder_kW','Uncoord_Feeder_kW','GA_Feeder_kW', ...
    'Baseline_MinV_pu','Uncoord_MinV_pu','GA_MinV_pu', ...
    'Baseline_MaxV_pu','Uncoord_MaxV_pu','GA_MaxV_pu', ...
    'Baseline_V634_Phases','Uncoord_V634_Phases','GA_V634_Phases', ...
    'Baseline_Converged','Uncoord_Converged','GA_Converged'});
t48 = splitvars(t48, {'Baseline_V634_Phases','Uncoord_V634_Phases','GA_V634_Phases'}, ...
    'NewVariableNames', {{'Baseline_V634_A_pu','Baseline_V634_B_pu','Baseline_V634_C_pu'}, ...
                         {'Uncoord_V634_A_pu','Uncoord_V634_B_pu','Uncoord_V634_C_pu'}, ...
                         {'GA_V634_A_pu','GA_V634_B_pu','GA_V634_C_pu'}});
out48 = fullfile(resultsDir, 'opendss_three_cases_48h.csv');
writetable(t48, out48);

hr24 = (0:23)';
t24 = table(hr24, loadMult24, sum(evUnc24,2), sum(evGA24,2), ...
    R24.base.kW, R24.unc.kW, R24.ga.kW, ...
    R24.base.vmin, R24.unc.vmin, R24.ga.vmin, ...
    R24.base.vmax, R24.unc.vmax, R24.ga.vmax, ...
    'VariableNames', {'Hour','LoadMultiplier','Uncoord_EV_kW','GA_EV_kW', ...
    'Baseline_Feeder_kW','Uncoord_Feeder_kW','GA_Feeder_kW', ...
    'Baseline_MinV_pu','Uncoord_MinV_pu','GA_MinV_pu', ...
    'Baseline_MaxV_pu','Uncoord_MaxV_pu','GA_MaxV_pu'});
out24 = fullfile(resultsDir, 'opendss_three_cases_periodic24h.csv');
writetable(t24, out24);

outMetrics = fullfile(resultsDir, 'opendss_three_cases_metrics.csv');
writetable(metricsTable, outMetrics);

%% 9. PLOTS
f1 = figure('Name', 'OpenDSS feeder power, 48 h', 'Color', 'w');
plot(hr, R48.base.kW, 'k-', 'LineWidth', 1.0); hold on;
plot(hr, R48.unc.kW, 'o-', 'LineWidth', 1.2);
plot(hr, R48.ga.kW, 's-', 'LineWidth', 1.2);
xlabel('Hour'); ylabel('Feeder real power (kW)');
title('OpenDSS Feeder Power: Baseline vs Uncoordinated vs GA (48 h)');
legend('Baseline (no EVs)', 'Uncoordinated', 'GA coordinated', 'Location', 'best');
grid on; xlim([0 nHours-1]);
saveas(f1, fullfile(resultsDir, 'opendss_three_cases_demand_48h.png'));

f2 = figure('Name', 'OpenDSS feeder power, periodic 24 h', 'Color', 'w');
plot(hr24, R24.base.kW, 'k-', 'LineWidth', 1.0); hold on;
plot(hr24, R24.unc.kW, 'o-', 'LineWidth', 1.2);
plot(hr24, R24.ga.kW, 's-', 'LineWidth', 1.2);
xlabel('Hour of day'); ylabel('Feeder real power (kW)');
title('OpenDSS Feeder Power, Periodic 24 h (fleet repeated daily)');
legend('Baseline (no EVs)', 'Uncoordinated', 'GA coordinated', 'Location', 'best');
grid on; xlim([0 23]);
saveas(f2, fullfile(resultsDir, 'opendss_three_cases_demand_periodic24h.png'));

f3 = figure('Name', 'OpenDSS voltage extremes, 48 h', 'Color', 'w');
plot(hr, R48.base.vmin, 'k-', hr, R48.unc.vmin, 'o-', hr, R48.ga.vmin, 's-', 'LineWidth', 1.1);
hold on;
plot(hr, R48.base.vmax, 'k--', hr, R48.unc.vmax, 'o--', hr, R48.ga.vmax, 's--', 'LineWidth', 1.0);
yline(0.95, ':', '0.95 p.u.'); yline(1.05, ':', '1.05 p.u.');
xlabel('Hour'); ylabel('Phase-node voltage (p.u.)');
title('OpenDSS Voltage Extremes (solid = minimum, dashed = maximum)');
legend('Baseline min', 'Uncoordinated min', 'GA min', 'Baseline max', ...
    'Uncoordinated max', 'GA max', 'Location', 'best');
grid on; xlim([0 nHours-1]);
saveas(f3, fullfile(resultsDir, 'opendss_three_cases_voltage_48h.png'));

%% 10. DONE
fprintf('\nSaved:\n%s\n%s\n%s\n', out48, out24, outMetrics);
fprintf(['\nScope: snapshot power flows; feeder loads scaled by baseline_24h ' ...
    'LoadMultiplier; EV load is one aggregate load per phase at bus %s.\n' ...
    'Check (a) above must PASS before the baseline column is trusted.\n'], evBus);

%% LOCAL FUNCTION: READ AND VALIDATE AN EV SCHEDULE CSV
function [hr, P] = read_ev_schedule(file, maxPhaseKW)
    if ~isfile(file)
        error('Schedule file not found: %s', file);
    end
    S = readtable(file);
    req = {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};
    if ~all(ismember(req, S.Properties.VariableNames))
        error('%s must contain: %s', file, strjoin(req, ', '));
    end
    [hr, ord] = sort(double(S.Hour(:)));
    P = double([S.Phase1_kW(:), S.Phase2_kW(:), S.Phase3_kW(:)]);
    P = P(ord, :);
    if numel(hr) ~= 48 || ~isequal(hr', 0:47)
        error('%s must contain Hour = 0..47 exactly once each.', file);
    end
    if any(~isfinite(P(:))) || any(P(:) < -1e-8)
        error('%s contains NaN/Inf or negative power.', file);
    end
    if any(P(:) > maxPhaseKW + 1e-6)
        error('%s exceeds the per-phase charger limit of %.2f kW.', file, maxPhaseKW);
    end
    P(P < 0) = 0;
end

%% LOCAL FUNCTION: NODE NAMES / PHASE-NODE MASK / BUS-634 NODE INDICES
function info = get_node_info(ckt, evBus)
    names = string(ckt.AllNodeNames(:));
    vpu = double(ckt.AllBusVmagPu(:));
    if numel(names) ~= numel(vpu) || isempty(names)
        error('AllNodeNames and AllBusVmagPu are inconsistent or empty.');
    end
    nodeNum = nan(numel(names), 1);
    for k = 1:numel(names)
        s = char(names(k));
        d = find(s == '.', 1, 'last');
        if ~isempty(d)
            nodeNum(k) = str2double(s(d+1:end));
        end
    end
    info.names = names;
    info.nodeNum = nodeNum;
    info.phaseMask = nodeNum >= 1 & nodeNum <= 3;
    info.idxEV = nan(1, 3);
    for p = 1:3
        k = find(strcmpi(names, sprintf('%s.%d', evBus, p)), 1);
        if ~isempty(k)
            info.idxEV(p) = k;
        end
    end
end

%% LOCAL FUNCTION: READ RESULTS OF THE CURRENT SOLUTION
function [kw, kvar, vmin, vmax, v634] = read_results(ckt, info)
    tp = double(ckt.TotalPower(:));
    kw = abs(tp(1));          % magnitude: OpenDSS reports power taken from sources as negative
    kvar = abs(tp(2));
    vpu = double(ckt.AllBusVmagPu(:));
    vv = vpu(info.phaseMask);
    vv = vv(isfinite(vv) & vv > 0);
    vmin = min(vv);
    vmax = max(vv);
    v634 = nan(1, 3);
    for p = 1:3
        if ~isnan(info.idxEV(p))
            v634(p) = vpu(info.idxEV(p));
        end
    end
end

%% LOCAL FUNCTION: SOLVE ONE CASE (one snapshot per row)
function R = solve_case(txt, ckt, info, evKW, loadMult, label)
    n = size(evKW, 1);
    R.kW = nan(n, 1);
    R.kvar = nan(n, 1);
    R.vmin = nan(n, 1);
    R.vmax = nan(n, 1);
    R.v634 = nan(n, 3);
    R.converged = false(n, 1);
    fprintf('Running %s (%d snapshots)...\n', label, n);
    for k = 1:n
        txt.Command = sprintf('Set LoadMult=%.8f', loadMult(k));
        for p = 1:3
            txt.Command = sprintf('Edit Load.EVPhase%d kW=%.8f kvar=0', p, evKW(k, p));
        end
        ckt.Solution.Solve;
        if ~ckt.Solution.Converged
            warning('%s: power flow did not converge at row %d.', label, k);
            continue;
        end
        R.converged(k) = true;
        [R.kW(k), R.kvar(k), R.vmin(k), R.vmax(k), R.v634(k, :)] = read_results(ckt, info);
    end
end

%% LOCAL CLEANUP FUNCTION
function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end
