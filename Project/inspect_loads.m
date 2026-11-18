
%% Inspect IEEE 13-Bus Loads and Load Shapes
clear;
clc;

masterFile = ...
    'C:\Users\Lenovo\Desktop\Project\IEEE13Nodeckt.dss';

DSSObj = actxserver('OpenDSSEngine.DSS');

if ~DSSObj.Start(0)
    delete(DSSObj);
    error('OpenDSS engine failed to start.');
end

cleanupObj = onCleanup(@() delete(DSSObj));

txt = DSSObj.Text;
txt.Command = ['Compile "' masterFile '"'];

ckt = DSSObj.ActiveCircuit;

if isempty(ckt.Name)
    error('No active circuit.');
end

fprintf('Circuit: %s\n\n', ckt.Name);

%% Inspect load names and assigned load shapes

loads = ckt.Loads;
loads.First;

LoadName = strings(0,1);
BusName = strings(0,1);
LoadShapeName = strings(0,1);
RatedKW = zeros(0,1);
RatedKvar = zeros(0,1);

while true

    name = string(loads.Name);

    if strlength(name) == 0
        break;
    end

    % Get the load properties using the text interface.
    txt.Command = ['? Load.' char(name) '.kW'];
    kw = str2double(strtrim(txt.Result));

    txt.Command = ['? Load.' char(name) '.kvar'];
    kvar = str2double(strtrim(txt.Result));

    txt.Command = ['? Load.' char(name) '.bus1'];
    bus = string(strtrim(txt.Result));

    txt.Command = ['? Load.' char(name) '.daily'];
    dailyShape = string(strtrim(txt.Result));

    LoadName(end+1,1) = name;
    BusName(end+1,1) = bus;
    LoadShapeName(end+1,1) = dailyShape;
    RatedKW(end+1,1) = kw;
    RatedKvar(end+1,1) = kvar;

    if loads.Next == 0
        break;
    end

end

loadTable = table(LoadName, BusName, RatedKW, ...
    RatedKvar, LoadShapeName);

disp(loadTable);

fprintf('\nLoads found: %d\n', height(loadTable));

%% Save inspection results

resultsDir = 'C:\Users\Lenovo\Desktop\Project\result';

if ~isfolder(resultsDir)
    mkdir(resultsDir);
end

writetable(loadTable, ...
    fullfile(resultsDir, 'feeder_load_inspection.csv'));

fprintf('Inspection table saved.\n');
