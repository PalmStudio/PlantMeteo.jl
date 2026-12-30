"""
    read_weather(file, args...; kwargs...)

Read a local weather file and convert it into a [`Weather`](@ref) table.

Use this when you already have station data, project CSV files, or archived meteorology that needs
to be mapped into PlantMeteo's canonical variables. Input files may include a commented YAML header
for metadata, and column transformations follow the familiar `source => transform => target` style.

# Arguments

- `file`: path to the local weather file to read.
- `args...`: column mapping or transformation rules applied before PlantMeteo standardizes column names.

# Keyword arguments

- `date_format`: primary `DateFormat` used to parse the `date` column.
- `date_formats`: optional extra `DateFormat` or collection of formats tried after `date_format`.
- `hour_format`: `DateFormat` used to parse `hour_start` and `hour_end` when they are stored as strings.
- `duration`: explicit duration override. A function parses an existing `duration` column or computes
  durations from the full table when no `duration` column exists; a vector is used as-is; any other
  value is repeated for every row.
- `forward_fill_date`: when `true`, fills missing `date` cells with the previous non-missing date before combining with `hour_start`.
- `input_units`: explicit units for canonical `Rh` and `P` columns. Use
  `(Rh=:percent, P=:hPa)` for a percent/hPa source. No unit is inferred from values.

# Transform patterns

- `:source => :target`: rename a column.
- `:source => (x -> f.(x)) => :target`: transform and rename a column.
- `:source`: keep a column as-is.

# Important behavior

- file variables are used as provided unless you transform them
- units are canonical unless a non-canonical source is declared with `input_units`
- if `duration` is not provided, PlantMeteo can infer it from `date`, `hour_start`, and `hour_end`
- legacy files with sparse date columns can be handled with `forward_fill_date=true`
- YAML metadata values are preserved as read; column transformations never parse or rename metadata
- normalization provenance is appended to the YAML-safe
  `import_normalization` metadata history without discarding earlier records

# Example

```julia
using PlantMeteo, Dates

file = joinpath(dirname(dirname(pathof(PlantMeteo))), "test", "data", "meteo.csv")

weather = read_weather(
    file,
    :temperature => :T,
    :relativeHumidity => :Rh,
    :wind => :Wind,
    :atmosphereCO2_ppm => :Cₐ,
    date_format = DateFormat("yyyy/mm/dd"),
    input_units = (Rh=:percent,)
)
```
"""
function read_weather(
    file, args...;
    date_format=Dates.DateFormat("yyyy-mm-ddTHH:MM:SS.s"),
    date_formats=nothing,
    hour_format=Dates.DateFormat("HH:MM:SS"),
    duration=nothing,
    forward_fill_date::Bool=false,
    input_units=(Rh=:fraction, P=:kPa),
)

    arguments = (args...,)
    data, metadata_ = read_weather_(file)

    # Apply the transformations eventually given by the user:
    data = transform_columns(data, arguments...)

    date = _compute_date_with_fallback(data, date_format, date_formats, hour_format; forward_fill_date=forward_fill_date)
    data = set_column(data, :date, date)
    data = set_column(data, :duration, compute_duration(data, hour_format, duration))

    # Rename the columns to the PlantMeteo convention (if any):
    data = standardize_columns!(ToPlantMeteoColumns(), data)

    normalized = normalize_weather_import(data; input_units)
    source_metadata = (; zip(Symbol.(keys(metadata_)), values(metadata_))...)
    metadata = _append_weather_import_provenance(source_metadata, normalized.provenance)

    return Weather(normalized.data, metadata)
end

function _compute_date_with_fallback(data, date_format, date_formats, hour_format; forward_fill_date::Bool=false)
    formats = Dates.DateFormat[date_format]
    if date_formats !== nothing
        if date_formats isa Dates.DateFormat
            push!(formats, date_formats)
        else
            append!(formats, collect(date_formats))
        end
    end

    # Keep first occurrence order while removing duplicates.
    uniq_formats = Dates.DateFormat[]
    seen = Set{String}()
    for fmt in formats
        k = string(fmt)
        k in seen && continue
        push!(seen, k)
        push!(uniq_formats, fmt)
    end

    last_err = nothing
    for fmt in uniq_formats
        try
            return compute_date(data, fmt, hour_format; forward_fill_date=forward_fill_date)
        catch err
            last_err = err
        end
    end

    last_err === nothing && error("No date format provided.")
    throw(last_err)
end

function _parse_date_cell(v, date_format, date_type)
    v === missing && return missing
    v isa Union{Dates.Date,Dates.DateTime} && return date_type(v)
    s = strip(string(v))
    (isempty(s) || lowercase(s) == "missing") && return missing
    return date_type(s, date_format)
end

function _parse_date_column(date_col, date_format; separate_hour=false)
    # Parsing a timestamp directly as Date silently drops its clock. A separate
    # hour_start column has its own parser and must still be combined below.
    has_clock = any(t -> t isa Union{Dates.DatePart{'H'},Dates.DatePart{'I'}}, date_format.tokens)
    date_type = has_clock && !separate_hour ? Dates.DateTime : Dates.Date
    return [_parse_date_cell(value, date_format, date_type) for value in date_col]
end

function _combine_date_and_hour(date_col, hour_col, hour_format)
    out = Vector{Union{Missing,Dates.DateTime}}(undef, length(date_col))
    for i in eachindex(date_col)
        d = date_col[i]
        if d === missing
            out[i] = missing
        else
            out[i] = d + parse_hour(hour_col[i], hour_format)
        end
    end
    return out
end

function _forward_fill_dates(date_col)
    out = collect(date_col)
    last_seen = nothing
    for i in eachindex(out)
        if out[i] === missing
            last_seen === nothing || (out[i] = last_seen)
        else
            last_seen = out[i]
        end
    end
    return out
end

function read_weather_(file)
    yaml_data = open(file, "r") do io
        yaml_data = ""
        is_yaml = true
        while is_yaml
            line = readline(io, keep=true)
            if line[1:2] == "#'"
                payload = line[3:end]
                # Human-authored headers often put one separator space after
                # `#'`. Remove only that separator; YAML indentation below the
                # top level is semantic and must survive write/read round trips.
                yaml_data *= startswith(payload, " ") ? chop(payload; head=1, tail=0) : payload
            else
                is_yaml = false
            end
        end
        return yaml_data
    end

    metadata_ = isempty(strip(yaml_data)) ? Dict{String,Any}() : YAML.load(yaml_data)
    metadata_ isa AbstractDict || throw(ArgumentError(
        "Weather metadata must be a YAML mapping, got $(typeof(metadata_)).",
    ))
    push!(metadata_, "file" => file)

    met_data = open(file, "r") do io
        while !eof(io)
            pos = position(io)
            line = readline(io; keep=true)
            startswith(line, "#") || (seek(io, pos); break)
        end
        Tables.columntable(CSV.File(io; comment="#"))
    end

    (data=met_data, metadata_=metadata_)
end

"""
    compute_date(data, date_format, hour_format; forward_fill_date=false)

Compute the `date` column depending on several cases:

- If it is already in data and is a `DateTime`, does nothing.
- If it is a `String`, tries and parse it using a user-input `DateFormat`
- If it is a `Date`, return it as is, or try to make it a `DateTime` if there's a column named
`hour_start`

# Arguments

- `data`: any `Tables.jl` compatible table, such as a `DataFrame`
- `date_format`: a `DateFormat` to parse the `date` column if it is a `String`
- `hour_format`: a `DateFormat` to parse the `hour_start` column if it is a `String`
- `forward_fill_date`: when `true`, missing dates are filled with the previous non-missing date
"""
function compute_date(
    data,
    date_format=Dates.DateFormat("yyyy-mm-ddTHH:MM:SS.s"),
    hour_format=Dates.DateFormat("HH:MM:SS"),
    ;
    forward_fill_date::Bool=false,
)
    hasproperty(data, :date) || error("The `date` column is missing from the weather data.")

    date = data.date
    if !(typeof(date[1]) == Dates.DateTime || typeof(date[1]) == Dates.Date)
        # There's a "date" column but it is not a DateTime or a Date.
        date = try
            _parse_date_column(date, date_format; separate_hour=hasproperty(data, :hour_start))
        catch e
            error(
                "The values in the `date` column cannot be parsed.",
                " Please check the format of the dates or provide the format as argument.\n",
                e
            )
        end
    end

    forward_fill_date && (date = _forward_fill_dates(date))

    first_idx = findfirst(x -> x !== missing, date)
    if first_idx !== nothing && hasproperty(data, :hour_start)
        first_val = date[first_idx]
        if first_val isa Dates.Date
            date = try
                _combine_date_and_hour(date, data.hour_start, hour_format)
            catch e
                error(
                    "The values in the `hour_start` column cannot be parsed.",
                    " Please check the format of the hours or provide the format as argument.",
                    e
                )
            end
        end
    end

    return date
end


"""
    compute_duration(data, hour_format, duration)

Compute the `duration` column depending on several cases:

- If `duration` is a function and a `duration` column exists, use it to parse that column.
- If `duration` is a function and no `duration` column exists, call it with the full table.
- If `duration` is a vector, use it as the duration column.
- If `duration` is any other non-`nothing` value, repeat it for every row.
- If `duration` is not provided but a duration column is already in the data, use it as-is.
- If `duration` is not provided, but there's a column named `hour_end` and another one either called `hour_start`
or `date`, compute the duration from the period between `hour_start` (or `date`) and `hour_end`.

# Arguments

- `data`: any `Tables.jl` compatible table, such as a `DataFrame`
- `hour_format`: a `DateFormat` to parse the `hour_start` and `hour_end` columns if they are `String`s.
- `duration`: an optional explicit duration override.
"""
function compute_duration(data, hour_format=Dates.DateFormat("HH:MM:SS"), duration=nothing)

    if duration !== nothing
        return explicit_duration(data, duration)
    end

    if hasproperty(data, :duration)
        duration = data.duration
    elseif hasproperty(data, :hour_end) && !hasproperty(data, :duration)
        hour_end = parse_hour.(data.hour_end, hour_format)

        if hasproperty(data, :hour_start)
            hour_start = parse_hour.(data.hour_start, hour_format)
            duration = Dates.canonicalize.(hour_end .- hour_start)
        elseif hasproperty(data, :date)
            duration = Dates.canonicalize.(hour_end .- Dates.Time.(data.date))
        end
    else
        # No `hour_end` in the data, we compute the duration as the difference between two consecutive
        # time steps:
        if hasproperty(data, :DateTime)
            duration = timesteps_durations(data.DateTime)
        elseif hasproperty(data, :date) && isa(data.date[1], Dates.DateTime)
            duration = timesteps_durations(data.date)
        elseif hasproperty(data, :date) && data.date[1] isa Dates.Date && hasproperty(data, :hour_start)
            hour_start = parse_hour.(data.hour_start, hour_format)
            duration = timesteps_durations(data.date .+ hour_start)
        else
            error(
                "The `duration` column cannot be computed because of a lack of information.",
                " Please provide `date` as a DateTime or `hour_end` or `hour_start` columns."
            )
        end
    end

    return duration
end

function explicit_duration(data, duration::Function)
    if hasproperty(data, :duration)
        return try
            duration.(data.duration)
        catch e
            error(
                "The values in the `duration` column cannot be parsed.",
                " Please check the format of the durations or provide the period unit as argument (e.g. Dates.Minute).",
                e
            )
        end
    end

    return normalize_explicit_duration(data, duration(data))
end

function explicit_duration(data, duration::Type{<:Dates.Period})
    hasproperty(data, :duration) || throw(ArgumentError("`duration=$(duration)` can only parse an existing `duration` column. Provide a constant $(duration)(...) value, a vector, or a function that computes durations from the table."))
    return try
        duration.(data.duration)
    catch e
        error(
            "The values in the `duration` column cannot be parsed.",
            " Please check the format of the durations or provide the period unit as argument (e.g. Dates.Minute).",
            e
        )
    end
end

function explicit_duration(data, duration::AbstractVector)
    return normalize_explicit_duration(data, duration)
end

function explicit_duration(data, duration)
    return fill(duration, table_row_count(data))
end

function table_row_count(data)
    columns = propertynames(data)
    isempty(columns) && return 0
    return length(getproperty(data, first(columns)))
end

function normalize_explicit_duration(data, duration::AbstractVector)
    expected = table_row_count(data)
    length(duration) == expected || throw(ArgumentError("The `duration` vector must have one value per row. Expected $expected values, got $(length(duration))."))
    return duration
end

function normalize_explicit_duration(data, duration)
    return fill(duration, table_row_count(data))
end

"""
    parse_hour(h, hour_format=Dates.DateFormat("HH:MM:SS"))

Parse an hour that can be of several formats:
- `Time`: return it as is
- `String`: try to parse it using the user-input `DateFormat`
- `DateTime`: transform it into a `Time`

# Arguments
- `h`: hour to parse
- `hour_format::DateFormat`: user-input format to parse the hours

# Examples

```jldoctest 1
julia> using PlantMeteo, Dates;
```

As a string:

```jldoctest 1
julia> PlantMeteo.parse_hour("12:00:00")
12:00:00
```

As a `Time`:

```jldoctest 1
julia> PlantMeteo.parse_hour(Dates.Time(12, 0, 0))
12:00:00
```

As a `DateTime`:

```jldoctest 1
julia> PlantMeteo.parse_hour(Dates.DateTime(2020, 1, 1, 12, 0, 0))
12:00:00
```
"""
function parse_hour(h, hour_format=Dates.DateFormat("HH:MM:SS"))
    typeof(h) == Dates.Time && return h

    if typeof(h) == String
        try
            h = Dates.Time(h, hour_format)
        catch e
            error(
                "Hour $h cannot be parsed into a Dates.Time with format $hour_format.",
                " Please check the format of the hours or provide the format as argument.",
                e
            )
        end
    end

    # If it is of DateTime type, transform it into a Time:
    if typeof(h) == Dates.DateTime
        h = Dates.Time(h)
    end

    return h
end
