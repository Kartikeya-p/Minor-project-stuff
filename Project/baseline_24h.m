

%% EV Fleet Project - 24-Hour Baseline with Explicit Load Profile
% IEEE 13-Bus feeder, without EVs
% Outputs:
%   baseline_24h.csv
%   baseline_24h_demand.png
%   baseline_24h_voltage.png
%
% IMPORTANT:
% The hourly multipliers below are illustrative assumptions.
% They are NOT extracted from the original research paper.
% Replace them with a verified feeder demand profile when available.

clear;
clc;
close all;

%% 1. CONFIGURATION

projectDir = 'C:\Users\Lenovo\Desktop\Project';

masterFile = fullfile(projectDir, 'IEEE13Nodeckt.dss');
resultsDir = fullfile(projectDir, 'result');

if ~isfile(masterFile)
    error('Master DSS file not found: %s', masterFile);
end

if ~isfolder(resultsDir)
    [ok, msg] = mkdir(resultsDir);
    if ~ok
        error('Cannot create results folder: %s', msg);
    end
end

%% 2. DEFINE THE HOURLY LOAD MULTIPLIERS

hour = (0:23)';

% Illustrative 24-hour demand shape.
% Multiplier 1.00 means the feeder's nominal load.
% These values must be replaced if an actual profile is available.
loadMultiplier24 = [
    0.78; 0.74; 0.72; 0.71; 0.72; 0.76;
    0.82; 0.88; 0.92; 0.94; 0.95; 0.96;
    0.95; 0.94; 0.93; 0.95; 1.00; 1.05;
    1.08; 1.06; 1.00; 0.94; 0.87; 0.82
];

if numel(loadMultiplier24) ~= 24 || ...
        any(~isfinite(loadMultiplier24)) || ...
        any(loadMultiplier24 <= 0)
    error('Invalid hourly load multiplier profile.');
end

%% 3. START OPENDSS

fprintf('Starting OpenDSS...\n');

try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error('Could not create OpenDSS COM engine: %s', ME.message);
end

if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end

cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj));

DSSText = DSSObj.Text;

%% 4. COMPILE FEEDER

DSSText.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;

if isempty(ckt.Name)
    error('No active circuit. Check the master DSS file.');
end

fprintf('Circuit loaded: %s\n', ckt.Name);

%% 5. RUN 24 INDEPENDENT SNAPSHOT POWER FLOWS

% Snapshot mode prevents the solution clock from being mistaken for
% a real time-series model. We apply the specified load multiplier
% explicitly before each hourly solve.

feederKW = nan(24,1);
feederKvar = nan(24,1);
minVoltagePU = nan(24,1);
maxVoltagePU = nan(24,1);
converged = false(24,1);

for h = 1:24

    mult = loadMultiplier24(h);

    % Scale the feeder's existing loads.
    DSSText.Command = 'Set Mode=Snapshot';
    DSSText.Command = sprintf('Set LoadMult=%.8f', mult);

    ckt.Solution.Solve;

    if ~ckt.Solution.Converged
        warning('Power flow failed at hour %d.', hour(h));
        continue;
    end

    converged(h) = true;

    %% Feeder power

    totalPower = double(ckt.TotalPower(:));

    if numel(totalPower) >= 2
        % Store magnitude, consistent with your existing scripts.
        feederKW(h) = abs(totalPower(1));
        feederKvar(h) = abs(totalPower(2));
    end

    %% Bus-node voltages in per unit

    busNames = string(ckt.AllBusNames(:));
    puValues = [];

    for b = 1:numel(busNames)

        ckt.SetActiveBus(char(busNames(b)));
        activeBus = ckt.ActiveBus;

        nodes = double(activeBus.Nodes(:));
        voltageData = double(activeBus.VMagAngle(:));
        voltageMagnitude = voltageData(1:2:end);

        baseKV = double(activeBus.kVBase);

        if isempty(baseKV) || ~isfinite(baseKV) || baseKV <= 0
            continue;
        end

        count = min(numel(nodes), numel(voltageMagnitude));

        if count == 0
            continue;
        end

        % Exclude neutral node 4; retain phase nodes 1, 2 and 3.
        nodePU = voltageMagnitude(1:count) ./ (baseKV * 1000);
        phaseMask = nodes(1:count) >= 1 & nodes(1:count) <= 3;

        nodePU = nodePU(phaseMask);
        nodePU = nodePU(isfinite(nodePU) & nodePU > 0);

        if ~isempty(nodePU)
            puValues = [puValues; nodePU(:)]; %#ok<AGROW>
        end
    end

    if ~isempty(puValues)
        minVoltagePU(h) = min(puValues);
        maxVoltagePU(h) = max(puValues);
    end

    fprintf(['Hour %02d | multiplier %.2f | feeder %.2f kW | ' ...
        'min voltage %.5f p.u.\n'], ...
        hour(h), mult, feederKW(h), minVoltagePU(h));
end

%% 6. VALIDATE RESULTS

if ~any(converged)
    error('No hourly power flow converged.');
end

if any(~converged)
    warning('%d hourly solves failed.', sum(~converged));
end

%% 7. SAVE RESULTS

baselineTable = table( ...
    hour, loadMultiplier24, feederKW, feederKvar, ...
    minVoltagePU, maxVoltagePU, converged, ...
    'VariableNames', { ...
    'Hour', 'LoadMultiplier', 'Feeder_kW', 'Feeder_kvar', ...
    'MinVoltage_pu', 'MaxVoltage_pu', 'Converged'});

disp(baselineTable);

csvFile = fullfile(resultsDir, 'baseline_24h.csv');
writetable(baselineTable, csvFile);

%% 8. PLOT FEEDER DEMAND

figure('Name', '24-Hour Baseline Demand');

plot(hour, feederKW, 'o-', 'LineWidth', 1.4);
xlabel('Hour of day');
ylabel('Feeder real-power magnitude (kW)');
title('IEEE 13-Bus Feeder - Baseline Demand');
grid on;
xlim([0 23]);

saveas(gcf, fullfile(resultsDir, 'baseline_24h_demand.png'));

%% 9. PLOT VOLTAGE EXTREMES

figure('Name', '24-Hour Baseline Voltage');

plot(hour, minVoltagePU, 'o-', 'LineWidth', 1.4);
hold on;
plot(hour, maxVoltagePU, 's-', 'LineWidth', 1.4);
yline(1.0, '--', '1.0 p.u.');

xlabel('Hour of day');
ylabel('Voltage (p.u.)');
title('Baseline Voltage Extremes');
legend('Minimum voltage', 'Maximum voltage', '1.0 p.u.', ...
    'Location', 'best');
grid on;
xlim([0 23]);

saveas(gcf, fullfile(resultsDir, 'baseline_24h_voltage.png'));

fprintf('\nBASELINE SIMULATION COMPLETED\n');
fprintf('Successful solves: %d/24\n', sum(converged));
fprintf('CSV saved to: %s\n', csvFile);
fprintf(['Note: results use an illustrative load multiplier profile. ' ...
    'Replace it with verified data before reporting research findings.\n']);

%% 10. CLEANUP

function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end
