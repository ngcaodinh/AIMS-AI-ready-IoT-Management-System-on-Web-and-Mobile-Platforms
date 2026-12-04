/* Candidate chưa đánh số. Scope FK đến cả point identity và device của envelope. */
CREATE TABLE public.rule_threshold_point_provenance (
    workspace_id uuid NOT NULL,
    device_id uuid NOT NULL,
    envelope_id uuid NOT NULL,
    point_index integer NOT NULL,
    schema_version smallint NOT NULL CHECK (schema_version=1),
    classification text NOT NULL CHECK (classification IN ('ELIGIBLE','UNUSABLE_MARKER','HISTORY_ONLY')),
    PRIMARY KEY (workspace_id,envelope_id,point_index),
    FOREIGN KEY (workspace_id,envelope_id,point_index)
        REFERENCES public.telemetry_points(workspace_id,envelope_id,point_index) ON DELETE CASCADE,
    FOREIGN KEY (workspace_id,envelope_id,device_id)
        REFERENCES public.telemetry_envelopes(workspace_id,envelope_id,device_id) ON DELETE CASCADE
);
REVOKE ALL ON public.rule_threshold_point_provenance FROM PUBLIC,iot_runtime;
