
%% Inspect IEEE 13-Bus Load Shapes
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

fprintf('\nCircuit: %s\n', ckt.Name);

%% List load shapes
txt.Command = 'Export LoadShapes';

fprintf('\nLoad shape export command issued.\n');
fprintf('Check the OpenDSS output directory for the exported file.\n');

%% List loads and their load-shape assignments
loads = ckt.Loads;
loads.First;

fprintf('\nLOADS IN THE FEEDER\n');
fprintf('-------------------\n');

while true

    loadName = string(loads.Name);

    if strlength(loadName) == 0
        break;
    end

    fprintf('Load: %s\n', loadName);

    % Advance to the next load.
    if loads.Next == 0
        break;
    end

end

fprintf('\nInspection completed.\n');
