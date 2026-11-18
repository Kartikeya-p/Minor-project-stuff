
%% EV Fleet Integration Project
% Uncoordinated EV Charging on IEEE 13-Bus Feeder
% MATLAB + OpenDSS
%
% This is a first-pass simulation:
% - 75 EVs
% - 48-hour simulation horizon
% - EVs connected at bus 634, phases 1, 2, and 3
% - Immediate charging at 3.3 kW
% - Existing feeder loads are preserved

clear;
clc;
close all;

%% 1. CONFIGURATION

masterFile = ...
    'C:\Users\Lenovo\Desktop\Project\IEEE13Nodeckt.dss';

resultsDir = ...
    'C:\Users\Lenovo\Desktop\Project\result';

nEV = 75;
nHours = 48;
nPhases = 3;
dt = 1;

evChargeKW = 3.3;
batteryKWh = 24;
rangeKm = 315;

minSOC = 0.20;
maxSOC = 1.00;

rng(41);

if ~isfile(masterFile)
    error('IEEE 13-bus master file not found. Check the path.');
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

    remaining = max(0,targetEnergy(i)-initialEnergy(i));

    for h = 0:nHours-1

        % Connected from evening arrival until next-day departure.
        connected = (h >= arrival(i)) && ...
                    (h < departure(i));

        if connected && remaining > 1e-8

            p = min(evChargeKW,remaining/dt);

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

requestedEnergy = sum(max(0,targetEnergy-initialEnergy));
scheduledEnergy = sum(energyDelivered);
unmetEnergy = sum(energyRemainingAtDeparture);

fprintf('\nEV SCHEDULE VALIDATION\n');
fprintf('----------------------\n');
fprintf('Number of EVs: %d\n',nEV);
fprintf('Requested energy: %.2f kWh\n',requestedEnergy);
fprintf('Scheduled energy: %.2f kWh\n',scheduledEnergy);
fprintf('Unmet energy at departure: %.2f kWh\n',unmetEnergy);
fprintf('Maximum aggregate EV demand: %.2f kW\n', ...
    max(sum(evSchedule,2)));

%% 5. PLOT THE 48-HOUR EV SCHEDULE

hour = (0:nHours-1)';

figure('Name','48-Hour EV Charging Schedule');

plot(hour,sum(evSchedule,2),'o-','LineWidth',1.4);

xlabel('Hour index');
ylabel('EV charging demand (kW)');
title('Uncoordinated EV Charging Schedule');

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    'uncoordinated_ev_schedule_48h.png'));

%% 6. START OPENDSS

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

cleanupObj = onCleanup(@() releaseOpenDSS(DSSObj));

txt = DSSObj.Text;

%% 7. COMPILE FEEDER

txt.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;

if isempty(ckt.Name)
    error('No active circuit after compilation.');
end

fprintf('Circuit loaded: %s\n',ckt.Name);

%% 8. ADD SEPARATE EV LOADS AT BUS 634

% Do not edit or replace the existing loads 634a, 634b, or 634c.
% Add separate EV loads at the corresponding phase nodes.

for p = 1:nPhases

    command = sprintf( ...
        ['New Load.EVPhase%d phases=1 bus1=634.%d ' ...
         'conn=wye model=1 kV=0.277 kW=0 kvar=0'], ...
         p,p);

    txt.Command = command;

end

%% 9. RUN THE 48-HOUR FEEDER SIMULATION

feederKW = nan(nHours,1);
feederKvar = nan(nHours,1);
minVoltagePU = nan(nHours,1);
maxVoltagePU = nan(nHours,1);

for h = 1:nHours

    % Set the EV charging power for the current hour.
    for p = 1:nPhases

        txt.Command = sprintf( ...
            'Edit Load.EVPhase%d kW=%.8f', ...
            p,evSchedule(h,p));

    end

    % Use snapshot mode for a controlled hourly comparison.
    % This avoids relying on unsupported time-series behaviour.
    txt.Command = 'Set Mode=Snapshot';

    ckt.Solution.Solve;

    if ~ckt.Solution.Converged
        warning('Power flow did not converge at hour %d.',h-1);
        continue;
    end

    % Extract feeder real and reactive power.
    totalPower = double(ckt.TotalPower(:));

    if numel(totalPower) >= 2
        feederKW(h) = abs(totalPower(1));
        feederKvar(h) = abs(totalPower(2));
    end

    % Extract bus-node voltages in per unit.
    names = string(ckt.AllBusNames(:));
    puValues = [];

    for b = 1:numel(names)

        ckt.SetActiveBus(char(names(b)));
        activeBus = ckt.ActiveBus;

        nodes = double(activeBus.Nodes(:));
        voltageData = double(activeBus.VMagAngle(:));
        voltageMagnitudes = voltageData(1:2:end);

        baseKV = double(activeBus.kVBase);

        if isempty(baseKV) || ...
                ~isfinite(baseKV) || baseKV <= 0
            continue;
        end

        count = min(numel(nodes),numel(voltageMagnitudes));

        if count > 0
            nodePU = voltageMagnitudes(1:count)/(baseKV*1000);
            puValues = [puValues; nodePU(:)];
        end

    end

    if ~isempty(puValues)
        minVoltagePU(h) = min(puValues);
        maxVoltagePU(h) = max(puValues);
    end

    fprintf('Hour %02d: EV = %.2f kW, feeder = %.2f kW\n', ...
        h-1,sum(evSchedule(h,:)),feederKW(h));

end

%% 10. CREATE RESULTS TABLE

resultsTable = table( ...
    hour, ...
    sum(evSchedule,2), ...
    feederKW, ...
    feederKvar, ...
    minVoltagePU, ...
    maxVoltagePU, ...
    'VariableNames', { ...
    'Hour', ...
    'EV_Demand_kW', ...
    'Feeder_kW', ...
    'Feeder_kvar', ...
    'MinVoltage_pu', ...
    'MaxVoltage_pu'});

disp(resultsTable);

%% 11. EXPORT RESULTS

writetable(resultsTable, ...
    fullfile(resultsDir,'uncoordinated_ev_results_48h.csv'));

scheduleTable = table( ...
    hour, ...
    evSchedule(:,1), ...
    evSchedule(:,2), ...
    evSchedule(:,3), ...
    'VariableNames', ...
    {'Hour','Phase1_kW','Phase2_kW','Phase3_kW'});

writetable(scheduleTable, ...
    fullfile(resultsDir,'uncoordinated_ev_schedule_48h.csv'));

fleetTable = table( ...
    (1:nEV)',arrival,departure,distanceKm, ...
    initialSOC,initialEnergy,targetEnergy, ...
    energyDelivered,energyRemainingAtDeparture, ...
    'VariableNames', { ...
    'EV_ID','ArrivalHour','DepartureHour', ...
    'Distance_km','InitialSOC','InitialEnergy_kWh', ...
    'TargetEnergy_kWh','EnergyDelivered_kWh', ...
    'UnmetEnergy_kWh'});

writetable(fleetTable, ...
    fullfile(resultsDir,'ev_fleet_energy_validation.csv'));

%% 12. PLOT FEEDER POWER AND EV DEMAND

figure('Name','48-Hour Uncoordinated EV Charging');

plot(hour,feederKW,'o-','LineWidth',1.4);
hold on;
plot(hour,sum(evSchedule,2),'s-','LineWidth',1.4);

xlabel('Hour index');
ylabel('Power (kW)');
title('Feeder Power and EV Charging Demand');

legend('Feeder power','EV charging demand', ...
    'Location','best');

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    'uncoordinated_ev_demand_48h.png'));

%% 13. PLOT VOLTAGE EXTREMES

figure('Name','48-Hour Voltage Extremes');

plot(hour,minVoltagePU,'o-','LineWidth',1.4);
hold on;
plot(hour,maxVoltagePU,'s-','LineWidth',1.4);
yline(1,'--','1.0 p.u.');

xlabel('Hour index');
ylabel('Voltage (p.u.)');
title('Voltage Extremes During EV Charging');

legend('Minimum voltage','Maximum voltage','1.0 p.u.', ...
    'Location','best');

grid on;
xlim([0 nHours-1]);

saveas(gcf,fullfile(resultsDir, ...
    'uncoordinated_ev_voltage_48h.png'));

%% 14. COMPLETION SUMMARY

fprintf('\n====================================\n');
fprintf('UNCOORDINATED EV SIMULATION FINISHED\n');
fprintf('====================================\n');
fprintf('Results folder: %s\n',resultsDir);
fprintf('EV energy requested: %.2f kWh\n',requestedEnergy);
fprintf('EV energy delivered: %.2f kWh\n',scheduledEnergy);
fprintf('Unmet energy: %.2f kWh\n',unmetEnergy);

if unmetEnergy > 1e-6
    fprintf(['WARNING: Some EVs did not receive their ' ...
        'requested energy before departure.\n']);
end

%% CLEANUP FUNCTION

function releaseOpenDSS(DSSObj)
    try
        delete(DSSObj);
    catch
    end
end
