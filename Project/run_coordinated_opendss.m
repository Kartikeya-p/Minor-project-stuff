
%% EV Fleet Integration Project
% OpenDSS Validation of GA-Coordinated EV Charging
% IEEE 13-Bus Distribution Feeder
%
% Inputs:
%   IEEE13Nodeckt.dss
%   coordinated_ev_schedule_GA.csv
%
% Outputs:
%   coordinated_opendss_results_48h.csv
%   coordinated_opendss_demand.png
%   coordinated_opendss_voltage.png
%
% Note: This script performs 48 snapshot power flows.
% It does not advance OpenDSS time-series load shapes.

clear;
clc;
close all;

%% 1. CONFIGURATION

projectDir = 'C:\Users\Lenovo\Desktop\Project';

masterFile = fullfile(projectDir,'IEEE13Nodeckt.dss');

resultsDir = fullfile(projectDir,'result');

scheduleFile = fullfile(resultsDir, ...
    'coordinated_ev_schedule_GA.csv');

if ~isfile(masterFile)
    error(['Master DSS file not found: ' masterFile newline ...
        'Update masterFile to the exact path of your feeder file.']);
end

if ~isfile(scheduleFile)
    error(['GA schedule file not found: ' scheduleFile newline ...
        'Run optimize_ev_ga.m first.']);
end

if ~isfolder(resultsDir)
    [ok,msg] = mkdir(resultsDir);
    if ~ok
        error('Cannot create results folder: %s',msg);
    end
end

%% 2. READ THE GA SCHEDULE

S = readtable(scheduleFile);

requiredColumns = ...
    {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'};

if ~all(ismember(requiredColumns,S.Properties.VariableNames))
    error('GA schedule CSV does not contain the expected columns.');
end

hour = S.Hour(:);

evPhasePower = [ ...
    S.Phase1_kW(:), ...
    S.Phase2_kW(:), ...
    S.Phase3_kW(:)];

nHours = height(S);
nPhases = 3;

if nHours ~= 48
    error('Expected 48 hourly rows; found %d.',nHours);
end

if any(~isfinite(evPhasePower(:))) || ...
        any(evPhasePower(:) < -1e-8)
    error('The GA schedule contains invalid or negative power values.');
end

% There are 25 EVs per phase, each rated at 3.3 kW.
maxPhasePower = 25*3.3;

if any(sum(evPhasePower > maxPhasePower+1e-6,1) > 0)
    error('Invalid phase power data.');
end

if any(evPhasePower(:) > maxPhasePower+1e-6)
    error('Aggregate charging power exceeds the phase rating.');
end

fprintf('Loaded GA schedule: %d hours.\n',nHours);
fprintf('Peak aggregate EV demand: %.2f kW\n', ...
    max(sum(evPhasePower,2)));

%% 3. START OPENDSS COM ENGINE

fprintf('\nStarting OpenDSS...\n');

try
    DSSObj = actxserver('OpenDSSEngine.DSS');
catch ME
    error(['Could not start OpenDSS COM engine. ' ...
        'Check that OpenDSS is installed and registered.\n%s'], ...
        ME.message);
end

startOK = DSSObj.Start(0);

if ~startOK
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end

cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj));

txt = DSSObj.Text;

%% 4. COMPILE THE IEEE 13-BUS FEEDER

txt.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;

if isempty(ckt.Name)
    error('No active circuit. Check the master DSS file.');
end

fprintf('Circuit loaded: %s\n',ckt.Name);

%% 5. CREATE EV LOADS AT BUS 634

% These are separate loads. Existing feeder loads are retained.
% Each EV load is single-phase, connected phase-to-neutral.
% For the IEEE 13-node feeder, phase-to-neutral voltage is
% approximately 0.277 kV at bus 634.

for p = 1:nPhases

    cmd = sprintf( ...
        ['New Load.EVPhase%d phases=1 bus1=634.%d ' ...
         'conn=wye model=1 kV=0.277 kW=0 kvar=0'], ...
        p,p);

    txt.Command = cmd;

end

%% 6. PREALLOCATE RESULTS

feederKW = nan(nHours,1);
feederKvar = nan(nHours,1);
minVoltagePU = nan(nHours,1);
maxVoltagePU = nan(nHours,1);
converged = false(nHours,1);

%% 7. RUN 48 SNAPSHOT POWER FLOWS

fprintf('\nRunning coordinated charging power flows...\n');

for h = 1:nHours

    % Update the EV charging loads for this hour.
    for p = 1:nPhases

        cmd = sprintf( ...
            'Edit Load.EVPhase%d kW=%.8f kvar=0', ...
            p,evPhasePower(h,p));

        txt.Command = cmd;

    end

    % Snapshot solves the current load condition.
    txt.Command = 'Set Mode=Snapshot';

    ckt.Solution.Solve;

    if ~ckt.Solution.Converged
        warning('OpenDSS did not converge at hour %d.',hour(h));
        continue;
    end

    converged(h) = true;

    %% 7A. TOTAL FEEDER POWER

    totalPower = double(ckt.TotalPower(:));

    if numel(totalPower) >= 2
        % Use magnitude because OpenDSS sign convention depends
        % on the direction of power flow.
        feederKW(h) = abs(totalPower(1));
        feederKvar(h) = abs(totalPower(2));
    end

    %% 7B. MINIMUM AND MAXIMUM BUS-NODE VOLTAGE

    busNames = string(ckt.AllBusNames(:));
    allPU = [];

    for b = 1:numel(busNames)

        ckt.SetActiveBus(char(busNames(b)));
        activeBus = ckt.ActiveBus;

        nodeNumbers = double(activeBus.Nodes(:));
        voltageData = double(activeBus.VMagAngle(:));

        % VMagAngle alternates magnitude and angle.
        voltageMagnitude = voltageData(1:2:end);

        % kVBase is the bus voltage base in kV.
        baseKV = double(activeBus.kVBase);

        if isempty(baseKV) || ~isfinite(baseKV) || baseKV <= 0
            continue;
        end

        n = min(numel(nodeNumbers),numel(voltageMagnitude));

        if n == 0
            continue;
        end

        % Convert volts to per unit using the bus voltage base.
        nodePU = voltageMagnitude(1:n)/(baseKV*1000);

        % Exclude neutral node 4 and any other non-phase nodes.
        phaseMask = nodeNumbers(1:n) >= 1 & ...
                    nodeNumbers(1:n) <= 3;

        nodePU = nodePU(phaseMask);
        nodePU = nodePU(isfinite(nodePU) & nodePU > 0);

        if ~isempty(nodePU)
            allPU = [allPU; nodePU(:)];
        end

    end

    if ~isempty(allPU)
        minVoltagePU(h) = min(allPU);
        maxVoltagePU(h) = max(allPU);
    end

    fprintf(['Hour %02d: EV demand = %.2f kW, ' ...
        'feeder power = %.2f kW, min voltage = %.4f p.u.\n'], ...
        hour(h),sum(evPhasePower(h,:)), ...
        feederKW(h),minVoltagePU(h));

end

%% 8. CHECK SIMULATION COMPLETENESS

if ~all(converged)
    warning('%d of %d hourly power flows did not converge.', ...
        sum(~converged),nHours);
end

if all(isnan(feederKW))
    error('No feeder power results were extracted.');
end

%% 9. SAVE HOURLY RESULTS

resultsTable = table( ...
    hour, ...
    evPhasePower(:,1), ...
    evPhasePower(:,2), ...
    evPhasePower(:,3), ...
    sum(evPhasePower,2), ...
    feederKW, ...
    feederKvar, ...
    minVoltagePU, ...
    maxVoltagePU, ...
    converged, ...
    'VariableNames', { ...
    'Hour', ...
    'EV_Phase1_kW', ...
    'EV_Phase2_kW', ...
    'EV_Phase3_kW', ...
    'Total_EV_kW', ...
    'Feeder_kW', ...
    'Feeder_kvar', ...
    'MinVoltage_pu', ...
    'MaxVoltage_pu', ...
    'Converged'});

outputCSV = fullfile(resultsDir, ...
    'coordinated_opendss_results_48h.csv');

writetable(resultsTable,outputCSV);

fprintf('\nResults saved to:\n%s\n',outputCSV);

%% 10. PLOT ACTUAL OPENDSS FEEDER POWER

figure('Name','Coordinated EV - OpenDSS Feeder Power');

plot(hour,feederKW,'o-','LineWidth',1.3);

xlabel('Hour index');
ylabel('Feeder power magnitude (kW)');
title('OpenDSS Feeder Power with GA-Coordinated EV Charging');

grid on;
xlim([min(hour),max(hour)]);

saveas(gcf,fullfile(resultsDir, ...
    'coordinated_opendss_demand.png'));

%% 11. PLOT VOLTAGE EXTREMES

figure('Name','Coordinated EV - OpenDSS Voltage');

plot(hour,minVoltagePU,'o-','LineWidth',1.3);
hold on;

plot(hour,maxVoltagePU,'s-','LineWidth',1.3);

yline(1.0,'--','1.0 p.u.');

xlabel('Hour index');
ylabel('Voltage (p.u.)');
title('OpenDSS Voltage Extremes with GA-Coordinated EV Charging');

legend('Minimum voltage','Maximum voltage','1.0 p.u.', ...
    'Location','best');

grid on;
xlim([min(hour),max(hour)]);

saveas(gcf,fullfile(resultsDir, ...
    'coordinated_opendss_voltage.png'));

%% 12. PRINT SUMMARY

validPower = feederKW(isfinite(feederKW));
validMinV = minVoltagePU(isfinite(minVoltagePU));
validMaxV = maxVoltagePU(isfinite(maxVoltagePU));

fprintf('\n============================================\n');
fprintf('COORDINATED OPENDSS SIMULATION FINISHED\n');
fprintf('============================================\n');

fprintf('Successful hourly solves: %d of %d\n', ...
    sum(converged),nHours);

if ~isempty(validPower)
    fprintf('Maximum feeder power magnitude: %.3f kW\n', ...
        max(validPower));
    fprintf('Minimum feeder power magnitude: %.3f kW\n', ...
        min(validPower));
end

if ~isempty(validMinV)
    fprintf('Minimum phase-node voltage: %.5f p.u.\n', ...
        min(validMinV));
end

if ~isempty(validMaxV)
    fprintf('Maximum phase-node voltage: %.5f p.u.\n', ...
        max(validMaxV));
end

fprintf('\nSaved output files:\n');
fprintf('%s\n',outputCSV);
fprintf('%s\n',fullfile(resultsDir, ...
    'coordinated_opendss_demand.png'));
fprintf('%s\n',fullfile(resultsDir, ...
    'coordinated_opendss_voltage.png'));

fprintf(['\nImportant: these are 48 snapshot power flows using ' ...
    'the feeder''s compiled static loads. Native daily load ' ...
    'shapes are not advanced by this script.\n']);

%% LOCAL CLEANUP FUNCTION

function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end
